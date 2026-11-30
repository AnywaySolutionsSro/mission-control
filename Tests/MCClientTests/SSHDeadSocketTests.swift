import Darwin
import Foundation
import MCProtocol
import Testing
@testable import MCClient

/// A Unix socket file at `path`: listening (a live master) when `listening`, else bound and
/// closed without `listen`, which refuses every connect (see docs/technical/testing.md).
/// Returns the listener to close, or -1.
private func makeSocket(_ path: String, listening: Bool) -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    precondition(bound == 0, "bind \(path)")
    guard listening else {
        close(fd)
        return -1
    }
    listen(fd, 4)
    return fd
}

private func exists(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0
}

private func refused(_ path: String) -> String {
    "Control socket connect(" + path + "): Connection refused"
}

/// FLK17: only this master's own socket, and only once nobody answers on it, is removed.
@Suite struct SSHDeadSocketTests {
    private let hash = String(repeating: "0123456789abcdef", count: 3).prefix(40).description
    private let otherHash = String(repeating: "f", count: 40)

    @Test func aDeadSocketOfOursIsRemoved() throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let directory = try SSHControlDirectory.prepare(candidates: [scratch.path + "/cm"])
        for (appKey, control, prefix) in [(false, false, ""), (false, true, "c-"), (true, false, "k-"), (true, true, "k-c-")] {
            let file = directory.path + "/" + prefix + hash
            _ = makeSocket(file, listening: false)
            let controlPath = directory.controlPath(appKey: appKey, controlChannel: control)
            #expect(directory.removeDeadSocket(reportedBy: "noise " + refused(file) + " more", expandedPath: file, controlPath: controlPath))
            #expect(!exists(file), "\(prefix)")
        }
    }

    /// A master that starts between the checks binds a new socket at the path: the file
    /// unlinked must be the one checked, so the new one is kept.
    @Test func aSocketReplacedWhileCheckedIsKept() throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let directory = try SSHControlDirectory.prepare(candidates: [scratch.path + "/cm"])
        let file = directory.path + "/k-" + hash
        _ = makeSocket(file, listening: false)
        let removed = directory.removeDeadSocket(
            reportedBy: refused(file), expandedPath: file, controlPath: directory.appKeyControlPath, owner: getuid()
        ) { path in
            unlink(path)
            _ = makeSocket(path, listening: false)
            return ECONNREFUSED
        }
        #expect(!removed && exists(file))
    }

    @Test func aLiveMastersSocketIsKept() throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let directory = try SSHControlDirectory.prepare(candidates: [scratch.path + "/cm"])
        let file = directory.path + "/k-" + hash
        let listener = makeSocket(file, listening: true)
        defer { close(listener) }
        // Even if ssh said refused (a master that has just started since), a connect that is
        // accepted keeps it.
        #expect(!directory.removeDeadSocket(reportedBy: refused(file), expandedPath: file, controlPath: directory.appKeyControlPath))
        #expect(exists(file))
    }

    @Test func anotherKeysOrChannelsSocketIsKept() throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let directory = try SSHControlDirectory.prepare(candidates: [scratch.path + "/cm"])
        let names = ["k-" + hash, "c-" + hash, "k-c-" + hash, hash]
        for name in names {
            _ = makeSocket(directory.path + "/" + name, listening: false)
        }
        // Each master's own report never reaches the other three's sockets.
        for (index, name) in names.enumerated() {
            let file = directory.path + "/" + name
            for (other, otherName) in names.enumerated() where other != index {
                let controlPath = directory.path + "/" + otherName.dropLast(40) + "%C"
                #expect(!directory.removeDeadSocket(reportedBy: refused(file), expandedPath: file, controlPath: controlPath), "\(name) as \(otherName)")
            }
            #expect(exists(file))
        }
    }

    @Test func sshsTemporaryNameIsKept() throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let directory = try SSHControlDirectory.prepare(candidates: [scratch.path + "/cm"])
        let temporary = directory.path + "/k-c-" + hash + ".AbCdEfGh01234567"
        _ = makeSocket(temporary, listening: false)
        let controlPath = directory.controlPath(appKey: true, controlChannel: true)
        #expect(!directory.removeDeadSocket(reportedBy: refused(temporary), expandedPath: temporary, controlPath: controlPath))
        #expect(exists(temporary))
    }

    @Test func anotherInstancesSocketIsKept() throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let directory = try SSHControlDirectory.prepare(candidates: [scratch.path + "/cm"])
        let elsewhere = try SSHControlDirectory.prepare(candidates: [scratch.path + "/other"])
        // Another instance's folder, and another host's master in ours: neither was named by
        // our ssh for our ControlPath, so neither is looked at.
        let theirs = elsewhere.path + "/k-" + hash
        let otherHost = directory.path + "/k-" + otherHash
        _ = makeSocket(theirs, listening: false)
        _ = makeSocket(otherHost, listening: false)
        #expect(!directory.removeDeadSocket(reportedBy: refused(theirs), expandedPath: theirs, controlPath: directory.appKeyControlPath))
        #expect(!directory.removeDeadSocket(reportedBy: refused(directory.path + "/k-" + hash), expandedPath: directory.path + "/k-" + hash,
                                            controlPath: directory.appKeyControlPath))
        #expect(exists(theirs))
        #expect(exists(otherHost))
    }

    /// The hash is pinned: ssh's report must name exactly the path `ssh -G` gave for this
    /// master, so a dead master of the same key for another host is never ours.
    @Test func aSameKeyOtherHostDeadSocketIsKept() throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let directory = try SSHControlDirectory.prepare(candidates: [scratch.path + "/cm"])
        let ours = directory.path + "/k-" + hash
        let otherHost = directory.path + "/k-" + otherHash
        _ = makeSocket(ours, listening: false)
        _ = makeSocket(otherHost, listening: false)
        #expect(!directory.removeDeadSocket(reportedBy: refused(otherHost), expandedPath: ours, controlPath: directory.appKeyControlPath))
        // Without ssh's answer on where the socket is, nothing is removed.
        #expect(!directory.removeDeadSocket(reportedBy: refused(ours), expandedPath: nil, controlPath: directory.appKeyControlPath))
        #expect(exists(ours) && exists(otherHost))
        #expect(directory.removeDeadSocket(reportedBy: refused(ours), expandedPath: ours, controlPath: directory.appKeyControlPath))
        #expect(!exists(ours) && exists(otherHost))
    }

    @Test func onlyAReportedRefusedSocketFileOwnedByUsIsRemoved() throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let directory = try SSHControlDirectory.prepare(candidates: [scratch.path + "/cm"])
        let file = directory.path + "/" + hash
        _ = makeSocket(file, listening: false)
        let controlPath = directory.controlPath
        for report in [nil, "", "Exit request sent.", "Control socket connect(" + file + "): No such file or directory",
                       "Control socket connect(" + file, refused(file).uppercased()] as [String?] {
            #expect(!directory.removeDeadSocket(reportedBy: report, expandedPath: file, controlPath: controlPath))
        }
        #expect(!directory.removeDeadSocket(reportedBy: refused(file), expandedPath: file, controlPath: controlPath, owner: getuid() + 1))
        #expect(exists(file))

        // Not a socket: a plain file, or a symlink to a dead socket, is kept.
        let plain = directory.path + "/c-" + hash
        FileManager.default.createFile(atPath: plain, contents: Data())
        #expect(!directory.removeDeadSocket(reportedBy: refused(plain), expandedPath: plain, controlPath: directory.controlPath(appKey: false, controlChannel: true)))
        let link = directory.path + "/k-" + hash
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: file)
        #expect(!directory.removeDeadSocket(reportedBy: refused(link), expandedPath: link, controlPath: directory.appKeyControlPath))
        #expect(exists(plain) && exists(link) && exists(file))

        // Already gone is nothing to do.
        #expect(!directory.removeDeadSocket(reportedBy: refused(directory.path + "/k-c-" + hash),
                                            expandedPath: directory.path + "/k-c-" + hash, controlPath: directory.controlPath(appKey: true, controlChannel: true)))
    }

    @Test func theNameMustBeTheControlPathWithFortyLowercaseHexCharacters() throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let directory = try SSHControlDirectory.prepare(candidates: [scratch.path + "/cm"])
        let folder = directory.path + "/"
        #expect(directory.isOwnSocket(folder + "k-" + hash, controlPath: directory.appKeyControlPath))
        let short = String(hash.dropLast())
        let names: [String] = [hash.uppercased(), short, hash + "0", short + "g", "../" + String(hash.dropLast(3))]
        let bad: [String] = names.map { folder + "k-" + $0 } + ["/k-" + hash]
        for file in bad {
            #expect(!directory.isOwnSocket(file, controlPath: directory.appKeyControlPath), "\(file)")
        }
        // A ControlPath that is not this directory's `%C` form claims nothing.
        #expect(!directory.isOwnSocket(folder + "k-" + hash, controlPath: "/elsewhere/k-%C"))
        #expect(!directory.isOwnSocket(folder + "k-" + hash, controlPath: folder + "k-%h"))
        #expect(SSHControlDirectory.refusedSocket(in: refused("/x")) == "/x")
        #expect(SSHControlDirectory.refusedSocket(in: "): Connection refused Control socket connect(/x") == nil)
        #expect(SSHControlDirectory.connectError(String(repeating: "/a", count: 100)) == ENAMETOOLONG)
        #expect(SSHControlDirectory.connectError(folder + "missing") == ENOENT)
        #expect(SSHControlDirectory.connectError(folder + "missing", makeSocket: {
            errno = EMFILE
            return -1
        }) == EMFILE)
    }
}

/// `SSHMaster.exit()` removes a master's socket only from what its own `ssh -O exit` said.
@Suite(.timeLimit(.minutes(1))) struct SSHMasterDeadSocketTests {
    private let host = HostAddress("studio")!
    private let hash = String(repeating: "a", count: 40)

    @Test func exitRemovesOnlyTheSocketItsSSHFoundDead() async throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let directory = try SSHControlDirectory.prepare(candidates: [scratch.path + "/cm"])
        let identity = try #require(SSHIdentity(keyPath: "/k/id", knownHostsPath: "/k/known_hosts"))
        let options = SSHOptions(controlDirectory: directory, identity: identity)
        let shared = directory.path + "/k-" + hash
        let control = directory.path + "/k-c-" + hash
        let otherKey = directory.path + "/" + hash
        let temporary = shared + ".AbCdEfGh01234567"
        for file in [shared, control, otherKey, temporary] {
            _ = makeSocket(file, listening: false)
        }
        let sharedExit = try #require(options.control(.exit, host: host))
        // The shared master's socket is stale; the control master answered (its own
        // exit unlinks its socket in real ssh, so whatever is left there is not ours to judge).
        let controlOption = "ControlPath=" + directory.path + "/k-c-%C"
        let launcher = MasterLauncher(
            stderr: { arguments in arguments == sharedExit ? refused(shared) : "Exit request sent." },
            configuration: { arguments in
                "user me\ncontrolpath " + (arguments.contains(controlOption) ? control : shared) + "\nport 22\n"
            })
        await SSHMaster(host: host, options: options, launcher: launcher, timeout: .milliseconds(200)).exit()
        #expect(launcher.launches.count == 4)
        #expect(!exists(shared))
        #expect(exists(control) && exists(otherKey) && exists(temporary))
    }

    @Test func aSameKeyOtherHostSocketSSHFoundDeadIsKept() async throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let directory = try SSHControlDirectory.prepare(candidates: [scratch.path + "/cm"])
        let options = SSHOptions(controlDirectory: directory)
        let ours = directory.path + "/" + hash
        let otherHost = directory.path + "/" + String(repeating: "b", count: 40)
        _ = makeSocket(otherHost, listening: false)
        // A report naming another host's socket (as if %C were computed for another host)
        // does not match where `ssh -G` says this master's socket is.
        let launcher = MasterLauncher(stderr: { _ in refused(otherHost) }, configuration: { _ in "controlpath " + ours + "\n" })
        await SSHMaster(host: host, options: options, launcher: launcher, timeout: .milliseconds(200)).exit()
        #expect(exists(otherHost))
    }

    @Test func aLiveMasterThatTimedOutIsKept() async throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let directory = try SSHControlDirectory.prepare(candidates: [scratch.path + "/cm"])
        let options = SSHOptions(controlDirectory: directory)
        let shared = directory.path + "/" + hash
        let listener = makeSocket(shared, listening: true)
        defer { close(listener) }
        // The pretend ssh never ends (an `-O exit` that timed out) and says nothing.
        await SSHMaster(host: host, options: options, launcher: MasterLauncher(), timeout: .milliseconds(50)).exit()
        #expect(exists(shared))
    }
}

@Suite(.timeLimit(.minutes(1))) struct SSHControlPathQueryTests {
    private let host = HostAddress("studio")!

    @Test func readsTheOneControlPathLine() throws {
        #expect(SSHControlPathQuery.controlPath(in: "user me\ncontrolpath /a/k-x\nport 22\n") == "/a/k-x")
        #expect(SSHControlPathQuery.controlPath(in: "user me\n") == nil)
        #expect(SSHControlPathQuery.controlPath(in: "controlpath /a\ncontrolpath /b\n") == nil)
        #expect(SSHControlPathQuery.controlPath(in: "") == nil)
        #expect(SSHControlPathQuery.arguments(options: .standalone, host: host) == nil)
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let options = SSHOptions(controlDirectory: try SSHControlDirectory.prepare(candidates: [scratch.path + "/cm"]))
        #expect(SSHControlPathQuery.arguments(options: options, host: host) == ["-G"] + options.arguments(host: host, remoteCommand: nil))
    }

    @Test func anUnfinishedOrFailedQueryNamesNothing() async {
        // ssh that never ends, and ssh that cannot start.
        #expect(await SSHControlPathQuery.run(arguments: ["-G"], launcher: MasterLauncher(), timeout: .milliseconds(50)) == nil)
        #expect(await SSHControlPathQuery.run(arguments: ["-G"], launcher: MasterLauncher(fails: true), timeout: .milliseconds(50)) == nil)
        let finished = MasterLauncher(configuration: { _ in "controlpath /a/b\n" })
        #expect(await SSHControlPathQuery.run(arguments: ["-G"], launcher: finished, timeout: .seconds(5)) == "/a/b")
    }

    @Test func outputOverTheLimitNamesNothing() async {
        var fds: [Int32] = [-1, -1]
        #expect(pipe(&fds) == 0)
        let collector = OutputCollector(fd: fds[0], limit: 4)
        _ = Array("controlpath /a\n".utf8).withUnsafeBytes { write(fds[1], $0.baseAddress, $0.count) }
        close(fds[1])
        #expect(await collector.text(grace: .seconds(5)) == nil)
        #expect(SSHControlPathQuery.outputLimit == 65_536)
    }
}
