import Darwin
import Foundation
import Testing
@testable import MCAccess

struct AuthorizedKeyLineTests {
    static let relay = "/Users/me/Library/Application Support/MissionControl/bin/mc-relay"
    static let socket = "/Users/me/Library/Application Support/MissionControl/control.sock"

    func line(
        sources: [String] = AuthorizedKeyLine.tailscaleSources,
        terminal: Bool = true,
        forwarding: ForwardingAccess = .none
    ) throws -> AuthorizedKeyLine {
        try AuthorizedKeyLine(
            key: Keys.key(), relayPath: Self.relay, socketPath: Self.socket,
            sources: sources, allowsTerminal: terminal, forwarding: forwarding
        )
    }

    @Test func theDefaultLineIsExactlyThis() throws {
        let key = Keys.key()
        let defaults = try AuthorizedKeyLine(key: key, relayPath: Self.relay, socketPath: Self.socket)
        #expect(defaults.text == """
        restrict,pty,command="'\(Self.relay)' --socket '\(Self.socket)' --key \(key.fingerprint)",\
        from="100.64.0.0/10,fd7a:115c:a1e0::/48" ssh-ed25519 \(key.base64) ai-mission-control
        """)
        #expect(defaults.forwarding == .none)
        #expect(!defaults.text.contains("\n"))
    }

    @Test func theTerminalAndTheNetworksAreOptional() throws {
        let bare = try line(sources: [], terminal: false)
        #expect(bare.options == ["restrict", "command=\"\(bare.command)\""])
        #expect(!bare.text.contains("pty"))
        #expect(!bare.text.contains("from="))
        #expect(try line(sources: ["192.168.1.0/24", "*.ts.net", "10.0.0.?"]).text.contains("from=\"192.168.1.0/24,*.ts.net,10.0.0.?\""))
    }

    @Test func forwardingIsLoopbackOnlyAndNeverRemote() throws {
        let any = try line(forwarding: .anyLoopbackPort)
        #expect(any.options.prefix(6) == [
            "restrict", "pty", "port-forwarding", "permitopen=\"127.0.0.1:*\"", "permitopen=\"[::1]:*\"",
            "permitlisten=\"\(AuthorizedKeyLine.deadListen)\"",
        ])
        let some = try line(terminal: false, forwarding: .ports([3000, 8080]))
        #expect(some.options.prefix(5) == [
            "restrict", "port-forwarding", "permitopen=\"127.0.0.1:3000\"", "permitopen=\"127.0.0.1:8080\"",
            "permitlisten=\"\(AuthorizedKeyLine.deadListen)\"",
        ])
        // Without forwarding, `restrict` alone forbids it.
        #expect(!(try line().text.contains("permitopen")))
        #expect(!(try line().text.contains("port-forwarding")))
    }

    @Test func noFieldCanBreakOutOfItsQuotes() {
        let hostile = [
            "/bin/sh\" ssh-rsa AAAA", "/tmp/a'b", "/tmp/a\nb", "/tmp/$(id)", "/tmp/a`id`", "/tmp/a\\b", "relative/path",
            "", "/tmp/a;b", "/tmp/a|b", "/tmp/a&b", "/tmp/~x", "/tmp/a\u{0}b", "/tmp/é",
        ]
        for path in hostile {
            #expect(throws: AccessError.self) {
                try AuthorizedKeyLine(key: Keys.key(), relayPath: path, socketPath: Self.socket)
            }
            #expect(throws: AccessError.self) {
                try AuthorizedKeyLine(key: Keys.key(), relayPath: Self.relay, socketPath: path)
            }
        }
        let sources = [
            "10.0.0.1\"", "10.0.0.1,no-pty", "a b", "10.0.0.1\n", "!10.0.0.1", "", "$HOME", "a'b", "a\\b",
            String(repeating: "1", count: 65),
        ]
        for source in sources {
            #expect(throws: AccessError.self) { try line(sources: [source]) }
        }
        #expect(throws: AccessError.self) { try line(sources: Array(repeating: "10.0.0.1", count: 17)) }
    }

    @Test func forwardedPortsAreChecked() {
        #expect(throws: AccessError.self) { try line(forwarding: .ports([])) }
        #expect(throws: AccessError.self) { try line(forwarding: .ports([0])) }
        #expect(throws: AccessError.self) { try line(forwarding: .ports(Array(1...33))) }
    }

    @Test func typedNetworksAreSplitOnCommasAndSpaces() {
        #expect(AuthorizedKeyLine.sources(from: " 100.64.0.0/10,192.168.1.0/24  10.0.0.1\n") == ["100.64.0.0/10", "192.168.1.0/24", "10.0.0.1"])
        #expect(AuthorizedKeyLine.sources(from: "  ").isEmpty)
    }

    @Test func theAppendCommandQuotesTheLineForTheShell() throws {
        let line = try line(sources: [], terminal: false)
        let quoted = line.text.replacingOccurrences(of: "'", with: "'\\''")
        #expect(line.appendCommand == "umask 077; mkdir -p ~/.ssh && printf '%s\\n' '\(quoted)' >> ~/.ssh/authorized_keys")
    }

    @Test func theAppendCommandWritesExactlyTheLine() throws {
        // Run for real, with HOME pointed at a temporary folder.
        let temp = try TempDir()
        defer { temp.cleanUp() }
        let line = try line()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", line.appendCommand]
        process.environment = ["HOME": temp.url.path, "PATH": "/usr/bin:/bin"]
        try process.run()
        process.waitUntilExit()
        let file = temp.url.appendingPathComponent(".ssh/authorized_keys")
        #expect(try String(contentsOf: file, encoding: .utf8) == line.text + "\n")
        #expect(temp.mode(file.path) == 0o600)
        #expect(temp.mode(temp.url.appendingPathComponent(".ssh").path) == 0o700)
    }

    @Test func theStudiosStandardPathsFollowTheUser() {
        let paths = AuthorizedKeyLine.standardPaths(user: "me")
        #expect(paths.relay == Self.relay)
        #expect(paths.socket == Self.socket)
    }
}

struct AuthorizedKeysInstallerTests {
    static let stamp = Date(timeIntervalSince1970: 1_800_000_000)

    func installer(_ temp: TempDir) -> AuthorizedKeysInstaller {
        AuthorizedKeysInstaller(directory: temp.url.appendingPathComponent(".ssh"), clock: { Self.stamp })
    }

    func line(_ byte: UInt8 = 1, sources: [String] = ["100.64.0.0/10"]) throws -> AuthorizedKeyLine {
        try AuthorizedKeyLine(key: Keys.key(byte), relayPath: "/opt/mc/mc-relay", socketPath: "/opt/mc/control.sock", sources: sources)
    }

    func backups(_ temp: TempDir) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: temp.url.appendingPathComponent(".ssh").path)
            .filter { $0.contains("mc-backup") }
    }

    @Test func createsThePrivateFolderAndFile() throws {
        let temp = try TempDir()
        defer { temp.cleanUp() }
        let installer = installer(temp)
        let line = try line()
        #expect(!installer.contains(line.key))
        #expect(try installer.install(line) == .installed)
        #expect(try String(contentsOf: installer.file, encoding: .utf8) == line.text + "\n")
        #expect(temp.mode(installer.directory.path) == 0o700)
        #expect(temp.mode(installer.file.path) == 0o600)
        #expect(installer.contains(line.key))
        #expect(try backups(temp).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: installer.file.path + ".mc-tmp"))
    }

    @Test func keepsOtherKeysAndBacksUpFirst() throws {
        let temp = try TempDir()
        defer { temp.cleanUp() }
        let installer = installer(temp)
        try FileManager.default.createDirectory(at: installer.directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        let personal = "# my keys\nssh-ed25519 \(Keys.key(9).base64) me@laptop\nssh-rsa AAAAB3 old"
        try Data(personal.utf8).write(to: installer.file)
        chmod(installer.file.path, 0o644)

        let line = try line()
        #expect(try installer.install(line) == .installed)
        #expect(try String(contentsOf: installer.file, encoding: .utf8) == personal + "\n" + line.text + "\n")
        #expect(temp.mode(installer.file.path) == 0o600)
        // An existing folder is left as it was.
        #expect(temp.mode(installer.directory.path) == 0o755)
        let backup = try #require(try backups(temp).first)
        #expect(backup == "authorized_keys.mc-backup-20270115-080000")
        let backupPath = installer.directory.appendingPathComponent(backup)
        #expect(try String(contentsOf: backupPath, encoding: .utf8) == personal)
        #expect(temp.mode(backupPath.path) == 0o600)
    }

    @Test func installingTwiceChangesNothing() throws {
        let temp = try TempDir()
        defer { temp.cleanUp() }
        let installer = installer(temp)
        let line = try line()
        try installer.install(line)
        var before = stat()
        lstat(installer.file.path, &before)
        #expect(try installer.install(line) == .alreadyInstalled)
        var after = stat()
        lstat(installer.file.path, &after)
        #expect(before.st_ino == after.st_ino)
        #expect(try backups(temp).isEmpty)
    }

    @Test func aChangedLineReplacesTheKeysOldOne() throws {
        let temp = try TempDir()
        defer { temp.cleanUp() }
        let installer = installer(temp)
        let other = try line(2)
        try installer.install(try line(sources: []))
        try installer.install(other)
        let narrowed = try line(sources: ["100.64.0.0/10"])
        #expect(try installer.install(narrowed) == .replaced)
        #expect(try String(contentsOf: installer.file, encoding: .utf8) == other.text + "\n" + narrowed.text + "\n")
        #expect(try backups(temp).count == 1)
    }

    @Test func anInstalledLineInALooseFileIsTightened() throws {
        let temp = try TempDir()
        defer { temp.cleanUp() }
        let installer = installer(temp)
        let line = try line()
        try installer.install(line)
        chmod(installer.file.path, 0o644)
        #expect(try installer.install(line) == .replaced)
        #expect(temp.mode(installer.file.path) == 0o600)
    }

    @Test func refusesWhatItShouldNotTouch() throws {
        let temp = try TempDir()
        defer { temp.cleanUp() }
        let installer = installer(temp)
        let line = try line()
        try FileManager.default.createDirectory(at: installer.directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])

        // A symlinked authorized_keys.
        let elsewhere = temp.url.appendingPathComponent("elsewhere")
        try Data("ssh-rsa AAAA x\n".utf8).write(to: elsewhere)
        symlink(elsewhere.path, installer.file.path)
        #expect(throws: AccessError.refusedFile(installer.file.path)) { try installer.install(line) }
        #expect(try String(contentsOf: elsewhere, encoding: .utf8) == "ssh-rsa AAAA x\n")
        #expect(!installer.contains(line.key))
        unlink(installer.file.path)

        // An absurdly large file.
        try Data(repeating: UInt8(ascii: "#"), count: AuthorizedKeysInstaller.maxFileBytes + 1).write(to: installer.file)
        #expect(throws: AccessError.refusedFile(installer.file.path)) { try installer.install(line) }
        unlink(installer.file.path)

        // A folder others can write to.
        chmod(installer.directory.path, 0o777)
        #expect(throws: AccessError.insecureDirectory(installer.directory.path)) { try installer.install(line) }
    }

    @Test func aLinesKeyIsFoundBehindItsOptions() throws {
        let key = Keys.key(5)
        #expect(AuthorizedKeysInstaller.key(ofLine: "restrict,command=\"x\" \(key.text) comment") == key)
        #expect(AuthorizedKeysInstaller.key(ofLine: key.text) == key)
        #expect(AuthorizedKeysInstaller.key(ofLine: "# \(key.text)") == nil)
        #expect(AuthorizedKeysInstaller.key(ofLine: "ssh-rsa AAAAB3") == nil)
        #expect(AuthorizedKeysInstaller.key(ofLine: "") == nil)
    }

    @Test func theStandardInstallerIsTheUsersOwnFolder() {
        // Only the path is read here: nothing is written outside temporary folders.
        #expect(AuthorizedKeysInstaller.standard().file.path == NSHomeDirectory() + "/.ssh/authorized_keys")
        #expect(AuthorizedKeysInstaller.standard().backupPath().contains("authorized_keys.mc-backup-"))
    }
}
