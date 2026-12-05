import Darwin
import Foundation
import MCHost
import MCProtocol
import Testing
@testable import MCAccess

struct SSHPublicKeyTests {
    @Test func parsesAnEd25519KeyAndDropsTheComment() throws {
        let key = Keys.key()
        let parsed = try #require(SSHPublicKey(line: "ssh-ed25519 \(key.base64) me@laptop \"evil\""))
        #expect(parsed == key)
        #expect(parsed.text == "ssh-ed25519 " + key.base64)
        #expect(!parsed.text.contains("me@laptop"))
    }

    @Test func refusesEverythingElse() {
        let key = Keys.key()
        #expect(SSHPublicKey(line: "") == nil)
        #expect(SSHPublicKey(line: "ssh-ed25519") == nil)
        #expect(SSHPublicKey(line: "ssh-rsa \(key.base64)") == nil)
        #expect(SSHPublicKey(line: "ssh-ed25519 not-base64!") == nil)
        #expect(SSHPublicKey(line: "ssh-ed25519 " + Data(repeating: 1, count: 51).base64EncodedString()) == nil)
        #expect(SSHPublicKey(line: "ssh-ed25519 " + key.blob.dropLast().base64EncodedString()) == nil)
        #expect(SSHPublicKey(line: "ssh-ed25519 \(key.base64) " + String(repeating: "c", count: 1024)) == nil)
        #expect(SSHPublicKey(blob: Data()) == nil)
        // Options in front are not a key line.
        #expect(SSHPublicKey(line: "restrict ssh-ed25519 \(key.base64)") == nil)
    }

    @Test func theFingerprintIsUnpaddedSHA256() {
        let fingerprint = Keys.key().fingerprint
        #expect(fingerprint.hasPrefix("SHA256:"))
        #expect(ClientDevice.fingerprint(from: fingerprint) == fingerprint)
        #expect(Keys.key(2).fingerprint != fingerprint)
    }
}

@Suite(.realProcesses) struct AppKeyStoreTests {
    @Test func thereIsNoKeyUntilOneIsMade() throws {
        let temp = try TempDir()
        defer { temp.cleanUp() }
        let store = AppKeyStore(paths: temp.keyPaths)
        #expect(try store.publicKey() == nil)
        #expect(!store.isUsable)
    }

    @Test func generatesAPrivateEd25519KeyInAPrivateFolder() async throws {
        let temp = try TempDir()
        defer { temp.cleanUp() }
        let paths = temp.keyPaths
        let store = AppKeyStore(paths: paths)
        let key = try await store.generate()

        #expect(paths.directory.path.hasSuffix("/AI Mission Control/ssh"))
        #expect(temp.mode(paths.appDirectory.path) == 0o700)
        #expect(temp.mode(paths.directory.path) == 0o700)
        #expect(temp.mode(paths.privateKey.path) == 0o600)
        #expect(try String(contentsOf: paths.privateKey, encoding: .utf8).hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----"))
        #expect(try String(contentsOf: paths.publicKey, encoding: .utf8).hasSuffix(" ai-mission-control\n"))
        #expect(store.isUsable)
        #expect(try store.publicKey() == key)

        // ssh-keygen agrees on the fingerprint.
        let listed = try await SystemProcessRunner().run(AppKeyStore.keygen, ["-lf", paths.publicKey.path], stdin: nil)
        #expect(String(decoding: listed.stdout, as: UTF8.self).contains(key.fingerprint))
    }

    @Test func anExistingKeyIsNeverOverwritten() async throws {
        let temp = try TempDir()
        defer { temp.cleanUp() }
        let first = try await AppKeyStore(paths: temp.keyPaths).generate()
        let runner = FakeRunner { _ in throw Refused() }
        let again = try await AppKeyStore(paths: temp.keyPaths, runner: runner).generate()
        #expect(again == first)
        #expect(runner.calls.isEmpty)
    }

    @Test func aKeyOthersCanReadIsRefused() async throws {
        let temp = try TempDir()
        defer { temp.cleanUp() }
        let store = AppKeyStore(paths: temp.keyPaths)
        _ = try await store.generate()
        chmod(temp.keyPaths.privateKey.path, 0o644)
        #expect(throws: AccessError.refusedFile(temp.keyPaths.privateKey.path)) { try store.publicKey() }
        #expect(!store.isUsable)

        chmod(temp.keyPaths.privateKey.path, 0o600)
        chmod(temp.keyPaths.directory.path, 0o755)
        #expect(throws: AccessError.insecureDirectory(temp.keyPaths.directory.path)) { try store.publicKey() }
    }

    @Test func aDamagedPublicKeyIsReported() async throws {
        let temp = try TempDir()
        defer { temp.cleanUp() }
        let store = AppKeyStore(paths: temp.keyPaths)
        _ = try await store.generate()
        try Data("ssh-rsa AAAA".utf8).write(to: temp.keyPaths.publicKey)
        #expect(throws: AccessError.self) { try store.publicKey() }
        try FileManager.default.removeItem(at: temp.keyPaths.publicKey)
        #expect(throws: AccessError.self) { try store.publicKey() }
    }

    @Test func aFailingKeygenIsReported() async throws {
        let temp = try TempDir()
        defer { temp.cleanUp() }
        let failing = FakeRunner { _ in FakeRunner.output("", status: 1) }
        await #expect(throws: AccessError.toolFailed("ssh-keygen could not make the key.")) {
            try await AppKeyStore(paths: temp.keyPaths, runner: failing).generate()
        }
        #expect(failing.calls == [.init(
            executable: "/usr/bin/ssh-keygen",
            arguments: ["-q", "-t", "ed25519", "-N", "", "-C", "ai-mission-control", "-f", temp.keyPaths.privateKey.path]
        )])
        let throwing = FakeRunner { _ in throw Refused() }
        await #expect(throws: AccessError.self) { try await AppKeyStore(paths: temp.keyPaths, runner: throwing).generate() }
        let silent = FakeRunner { _ in FakeRunner.output("") }
        await #expect(throws: AccessError.toolFailed("ssh-keygen made no key.")) {
            try await AppKeyStore(paths: temp.keyPaths, runner: silent).generate()
        }
    }

    @Test func aFolderThatIsNotPrivateStopsGeneration() async throws {
        let temp = try TempDir()
        defer { temp.cleanUp() }
        try FileManager.default.createDirectory(at: temp.keyPaths.appDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        await #expect(throws: AccessError.insecureDirectory(temp.keyPaths.appDirectory.path)) {
            try await AppKeyStore(paths: temp.keyPaths).generate()
        }
    }

    @Test func theStandardFolderIsTheAppsOwn() {
        #expect(AppKeyPaths.standard().directory.path.hasSuffix("/Library/Application Support/AI Mission Control/ssh"))
        #expect(AppKeyPaths.standard().knownHosts.lastPathComponent == "known_hosts")
    }
}

struct SecureFilesTests {
    @Test func aDirectoryThatCannotBeCreatedIsInsecure() throws {
        let temp = try TempDir()
        defer { temp.cleanUp() }
        let nested = temp.url.appendingPathComponent("missing/child").path
        #expect(throws: AccessError.insecureDirectory(nested)) { try SecureFiles.privateDirectory(nested) }
        // A file is not a directory.
        let file = temp.url.appendingPathComponent("file").path
        try SecureFiles.replace(Data("x".utf8), at: file, mode: 0o600)
        #expect(throws: AccessError.insecureDirectory(file)) { try SecureFiles.privateDirectory(file) }
    }

    @Test func replacingFailsCleanly() throws {
        let temp = try TempDir()
        defer { temp.cleanUp() }
        let orphan = temp.url.appendingPathComponent("missing/file").path
        #expect(throws: AccessError.writeFailed(orphan)) { try SecureFiles.replace(Data(), at: orphan, mode: 0o600) }
        // A non-empty directory in the way: the rename fails and the temporary file is removed.
        let blocked = temp.url.appendingPathComponent("blocked")
        try FileManager.default.createDirectory(at: blocked.appendingPathComponent("child"), withIntermediateDirectories: true)
        #expect(throws: AccessError.writeFailed(blocked.path)) { try SecureFiles.replace(Data("x".utf8), at: blocked.path, mode: 0o600) }
        #expect(!FileManager.default.fileExists(atPath: blocked.path + ".mc-tmp"))
    }

    @Test func onlyRegularFilesOfOursAreRead() throws {
        let temp = try TempDir()
        defer { temp.cleanUp() }
        let target = temp.url.appendingPathComponent("target").path
        try SecureFiles.replace(Data("secret".utf8), at: target, mode: 0o600)
        let link = temp.url.appendingPathComponent("link").path
        symlink(target, link)
        #expect(throws: AccessError.refusedFile(link)) { try SecureFiles.regularFile(link) }
        #expect(try SecureFiles.regularFile(temp.url.appendingPathComponent("none").path) == nil)
        #expect(try SecureFiles.regularFile(target)?.mode == 0o600)
    }

    @Test func everyErrorHasAMessage() {
        let errors: [AccessError] = [
            .insecureDirectory("/a"), .refusedFile("/b"), .writeFailed("/c"), .toolFailed("tool"), .invalid("bad"),
        ]
        #expect(errors.map(\.message) == [
            "/a must be a private folder owned by you.",
            "/b is not a regular file owned by you, so it was left alone.",
            "Couldn’t write /c.",
            "tool",
            "bad",
        ])
    }
}

struct HostKeyPinnerTests {
    static let config = "user me\nhostname studio.tail1234.ts.net\nport 22\nhostname ignored.example\n"

    func runner(config: String = HostKeyPinnerTests.config, scan: String) -> FakeRunner {
        FakeRunner { call in
            call.executable == "/usr/bin/ssh" ? FakeRunner.output(config) : FakeRunner.output(scan)
        }
    }

    @Test func scansTheHostSSHResolvesAndPinsNothingYet() async throws {
        let temp = try TempDir()
        defer { temp.cleanUp() }
        let key = Keys.key(7)
        let runner = runner(scan: "# studio:22 SSH-2.0-OpenSSH_10.5\nstudio.tail1234.ts.net \(key.text)\n")
        let pinner = HostKeyPinner(paths: temp.keyPaths, runner: runner)
        let scanned = try await pinner.scan(try #require(HostAddress("me@studio")))

        #expect(scanned == ScannedHostKey(pattern: "studio.tail1234.ts.net", key: key))
        #expect(scanned.fingerprint == key.fingerprint)
        #expect(runner.calls == [
            .init(executable: "/usr/bin/ssh", arguments: ["-G", "--", "me@studio"]),
            .init(executable: "/usr/bin/ssh-keyscan", arguments: ["-T", "5", "-t", "ed25519", "-p", "22", "--", "studio.tail1234.ts.net"]),
        ])
        #expect(pinner.pinned() == nil)
        #expect(!FileManager.default.fileExists(atPath: temp.keyPaths.knownHosts.path))
    }

    @Test func anotherPortIsPinnedInBrackets() async throws {
        let temp = try TempDir()
        defer { temp.cleanUp() }
        let key = Keys.key()
        let runner = runner(config: "hostname 100.101.102.103\nport 2222\n", scan: "[100.101.102.103]:2222 \(key.text)\n")
        let scanned = try await HostKeyPinner(paths: temp.keyPaths, runner: runner).scan(try #require(HostAddress("studio")))
        #expect(scanned.pattern == "[100.101.102.103]:2222")
        #expect(runner.calls[1].arguments.contains("2222"))
    }

    @Test func pinningWritesOnePrivateLineAndReadsItBack() throws {
        let temp = try TempDir()
        defer { temp.cleanUp() }
        let pinner = HostKeyPinner(paths: temp.keyPaths)
        let scanned = ScannedHostKey(pattern: "studio.local", key: Keys.key(3))
        try pinner.pin(scanned)
        #expect(try String(contentsOf: temp.keyPaths.knownHosts, encoding: .utf8) == "studio.local \(Keys.key(3).text)\n")
        #expect(temp.mode(temp.keyPaths.knownHosts.path) == 0o600)
        #expect(temp.mode(temp.keyPaths.directory.path) == 0o700)
        #expect(pinner.pinned() == scanned)

        // A second pin replaces the first: one Studio, one key.
        try pinner.pin(ScannedHostKey(pattern: "studio.local", key: Keys.key(4)))
        #expect(pinner.pinned()?.key == Keys.key(4))
    }

    @Test func aTamperedPinIsNotTrusted() throws {
        let temp = try TempDir()
        defer { temp.cleanUp() }
        let pinner = HostKeyPinner(paths: temp.keyPaths)
        try pinner.pin(ScannedHostKey(pattern: "studio.local", key: Keys.key()))
        chmod(temp.keyPaths.knownHosts.path, 0o644)
        #expect(pinner.pinned() == nil)
        chmod(temp.keyPaths.knownHosts.path, 0o600)
        try Data("garbage".utf8).write(to: temp.keyPaths.knownHosts)
        #expect(pinner.pinned() == nil)
        try Data("studio.local ssh-rsa AAAA\n".utf8).write(to: temp.keyPaths.knownHosts)
        #expect(pinner.pinned() == nil)
    }

    @Test func failuresNameWhatWentWrong() async throws {
        let temp = try TempDir()
        defer { temp.cleanUp() }
        let host = try #require(HostAddress("studio"))
        let unresolved = FakeRunner { _ in FakeRunner.output("", status: 255) }
        await #expect(throws: AccessError.toolFailed("ssh could not resolve studio.")) {
            try await HostKeyPinner(paths: temp.keyPaths, runner: unresolved).scan(host)
        }
        let throwing = FakeRunner { _ in throw Refused() }
        await #expect(throws: AccessError.self) { try await HostKeyPinner(paths: temp.keyPaths, runner: throwing).scan(host) }
        let silent = runner(scan: "")
        await #expect(throws: AccessError.toolFailed("studio.tail1234.ts.net did not answer with an Ed25519 host key. Is Remote Login on?")) {
            try await HostKeyPinner(paths: temp.keyPaths, runner: silent).scan(host)
        }
        let scanFails = FakeRunner { call in
            call.executable == "/usr/bin/ssh" ? FakeRunner.output(Self.config) : FakeRunner.output("", status: 1)
        }
        await #expect(throws: AccessError.self) { try await HostKeyPinner(paths: temp.keyPaths, runner: scanFails).scan(host) }
        let scanThrows = FakeRunner { call in
            guard call.executable == "/usr/bin/ssh" else { throw Refused() }
            return FakeRunner.output(Self.config)
        }
        await #expect(throws: AccessError.self) { try await HostKeyPinner(paths: temp.keyPaths, runner: scanThrows).scan(host) }
    }

    @Test func theResolvedHostMustBePlain() {
        #expect(HostKeyPinner.target(fromConfig: "hostname studio\n")?.port == 22)
        #expect(HostKeyPinner.target(fromConfig: "hostname fd7a:115c:a1e0::1\nport 22\n")?.host == "fd7a:115c:a1e0::1")
        #expect(HostKeyPinner.target(fromConfig: "port 22\n") == nil)
        #expect(HostKeyPinner.target(fromConfig: "hostname -oProxyCommand=evil\nport 22\n") == nil)
        #expect(HostKeyPinner.target(fromConfig: "hostname a b\nport 22\n") == nil)
        #expect(HostKeyPinner.target(fromConfig: "hostname studio\nport 0\n") == nil)
        #expect(HostKeyPinner.target(fromConfig: "hostname studio\nport many\n") == nil)
        #expect(HostKeyPinner.target(fromConfig: "hostname\nport 22\n") == nil)
        #expect(!HostKeyPinner.isPlainHost(""))
        #expect(!HostKeyPinner.isPlainHost(String(repeating: "a", count: 256)))
    }

    @Test func onlyAnEd25519LineCountsAsAScannedKey() {
        let key = Keys.key()
        #expect(HostKeyPinner.key(fromScan: "# comment\nhost ssh-rsa AAAA\nhost\nhost \(key.text)\n") == key)
        #expect(HostKeyPinner.key(fromScan: "# host \(key.text)\n") == nil)
        #expect(HostKeyPinner.key(fromScan: "") == nil)
    }
}
