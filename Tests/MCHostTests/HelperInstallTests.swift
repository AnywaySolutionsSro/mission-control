import Darwin
import Foundation
import Testing
@testable import MCHost

/// A temporary host root with a fake bundled `mc-relay`; removed by `cleanUp()`.
private struct InstallRoot {
    let base: URL
    let paths: HostPaths
    let bundled: URL

    init() throws {
        base = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-inst-" + UUID().uuidString.prefix(8))
        paths = HostPaths(root: base.appendingPathComponent("root"))
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try paths.prepare()
        let bundle = base.appendingPathComponent("Old Name.app/Contents/MacOS")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        bundled = bundle.appendingPathComponent("mc-relay")
        try writeBundled("#!/bin/sh\necho v1\n")
    }

    func writeBundled(_ text: String) throws {
        try Data(text.utf8).write(to: bundled)
        chmod(bundled.path, 0o755)
    }

    func cleanUp() {
        chmod(paths.installedRelay.path, 0o600)
        try? FileManager.default.removeItem(at: base)
    }

    func info(_ path: String) -> stat {
        var info = stat()
        lstat(path, &info)
        return info
    }
}

@Suite struct HelperInstallTests {
    @Test func installsACopyInAPrivateDirectory() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        #expect(try root.paths.installRelay(from: root.bundled))
        #expect(root.paths.installedRelay.path == root.paths.root.path + "/bin/mc-relay")
        #expect(try Data(contentsOf: root.paths.installedRelay) == Data(contentsOf: root.bundled))
        let relay = root.info(root.paths.installedRelay.path)
        #expect(relay.st_mode & S_IFMT == S_IFREG)
        #expect(relay.st_mode & 0o7777 == 0o755)
        #expect(relay.st_uid == getuid())
        let dir = root.info(root.paths.binDir.path)
        #expect(dir.st_mode & 0o777 == 0o700)
        #expect(dir.st_uid == getuid())
        #expect(!FileManager.default.fileExists(atPath: root.paths.installedRelay.path + ".tmp"))
    }

    @Test func theInstalledCopyRunsAfterTheBundleIsGone() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        try root.paths.installRelay(from: root.bundled)
        try FileManager.default.removeItem(at: root.bundled)
        let process = Process()
        process.executableURL = root.paths.installedRelay
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(String(decoding: output, as: UTF8.self) == "v1\n")
    }

    @Test func anIdenticalCopyIsLeftAlone() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        try root.paths.installRelay(from: root.bundled)
        let before = root.info(root.paths.installedRelay.path).st_ino
        #expect(try !root.paths.installRelay(from: root.bundled))
        #expect(root.info(root.paths.installedRelay.path).st_ino == before)
    }

    @Test func aChangedHelperReplacesTheCopy() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        try root.paths.installRelay(from: root.bundled)
        try root.writeBundled("#!/bin/sh\necho v2\n")
        #expect(try root.paths.installRelay(from: root.bundled))
        #expect(try String(contentsOf: root.paths.installedRelay, encoding: .utf8) == "#!/bin/sh\necho v2\n")
        #expect(root.info(root.paths.installedRelay.path).st_mode & 0o7777 == 0o755)
    }

    @Test func aWrongModeIsRepaired() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        try root.paths.installRelay(from: root.bundled)
        chmod(root.paths.installedRelay.path, 0o777)
        #expect(try root.paths.installRelay(from: root.bundled))
        #expect(root.info(root.paths.installedRelay.path).st_mode & 0o7777 == 0o755)
    }

    @Test func aSymlinkInTheWayIsRefusedAndLeftAlone() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        try FileManager.default.createDirectory(at: root.paths.binDir, withIntermediateDirectories: false)
        chmod(root.paths.binDir.path, 0o700)
        let elsewhere = root.base.appendingPathComponent("elsewhere")
        try Data("keep".utf8).write(to: elsewhere)
        symlink(elsewhere.path, root.paths.installedRelay.path)
        #expect(throws: HostPathsError.refusedFile(root.paths.installedRelay.path)) {
            try root.paths.installRelay(from: root.bundled)
        }
        #expect(root.info(root.paths.installedRelay.path).st_mode & S_IFMT == S_IFLNK)
        #expect(try String(contentsOf: elsewhere, encoding: .utf8) == "keep")
    }

    @Test func aDirectoryInTheWayIsRefused() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        try FileManager.default.createDirectory(at: root.paths.installedRelay, withIntermediateDirectories: true)
        chmod(root.paths.binDir.path, 0o700)
        #expect(throws: HostPathsError.refusedFile(root.paths.installedRelay.path)) {
            try root.paths.installRelay(from: root.bundled)
        }
    }

    @Test func anUnreadableFileInTheWayIsRefused() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        try root.paths.installRelay(from: root.bundled)
        try root.writeBundled("#!/bin/sh\necho v2\n")
        chmod(root.paths.installedRelay.path, 0o000)
        #expect(throws: HostPathsError.refusedFile(root.paths.installedRelay.path)) {
            try root.paths.installRelay(from: root.bundled)
        }
    }

    @Test func anotherUsersFileIsRefused() throws {
        // Owned by root: never ours in a test run.
        #expect(throws: HostPathsError.refusedFile("/private/etc/hosts")) {
            try HostPaths.existingFile("/private/etc/hosts")
        }
        #expect(try HostPaths.existingFile("/private/etc/no-such-mc-file") == nil)
    }

    @Test func anInsecureBinDirectoryIsRefused() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        try FileManager.default.createDirectory(at: root.paths.binDir, withIntermediateDirectories: false)
        chmod(root.paths.binDir.path, 0o755)
        #expect(throws: HostPathsError.insecureDirectory(root.paths.binDir.path)) {
            try root.paths.installRelay(from: root.bundled)
        }
    }

    @Test func aMissingOrOversizedSourceIsUnreadable() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        let missing = root.base.appendingPathComponent("missing")
        #expect(throws: HostPathsError.unreadableSource(missing.path)) {
            try root.paths.installRelay(from: missing)
        }
        let huge = root.base.appendingPathComponent("huge")
        #expect(FileManager.default.createFile(atPath: huge.path, contents: nil))
        truncate(huge.path, off_t(HostPaths.maxHelperBytes + 1))
        #expect(throws: HostPathsError.unreadableSource(huge.path)) {
            try root.paths.installRelay(from: huge)
        }
        #expect(!FileManager.default.fileExists(atPath: root.paths.installedRelay.path))
    }

    @Test func aStaleTemporaryFileIsReplaced() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        try FileManager.default.createDirectory(at: root.paths.binDir, withIntermediateDirectories: false)
        chmod(root.paths.binDir.path, 0o700)
        try Data("half".utf8).write(to: URL(fileURLWithPath: root.paths.installedRelay.path + ".tmp"))
        #expect(try root.paths.installRelay(from: root.bundled))
        #expect(!FileManager.default.fileExists(atPath: root.paths.installedRelay.path + ".tmp"))
    }

    @Test func aTemporaryPathThatCannotBeCreatedFails() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        let temp = root.paths.installedRelay.path + ".tmp"
        try FileManager.default.createDirectory(atPath: temp, withIntermediateDirectories: true)
        chmod(root.paths.binDir.path, 0o700)
        #expect(throws: HostPathsError.writeFailed(temp)) {
            try root.paths.installRelay(from: root.bundled)
        }
    }

    @Test func aFailedRenameRemovesTheTemporaryFile() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        let target = root.base.appendingPathComponent("busy")
        try FileManager.default.createDirectory(at: target.appendingPathComponent("inside"), withIntermediateDirectories: true)
        #expect(throws: HostPathsError.writeFailed(target.path)) {
            try HostPaths.replaceAtomically(Data("x".utf8), at: target.path, mode: 0o600)
        }
        #expect(!FileManager.default.fileExists(atPath: target.path + ".tmp"))
    }
}

/// SEC4: a relay that cannot be installed never leaves the old one serving the app's key.
struct RelayInstallFailClosedTests {
    @Test func aFailedInstallRemovesTheOldRelay() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        let installed = root.paths.installedRelay.path
        #expect(root.paths.installRelayFailingClosed(from: root.bundled) == .installed)
        #expect(root.paths.installRelayFailingClosed(from: root.bundled) == .unchanged)
        // No relay in the app: the old copy goes.
        #expect(root.paths.installRelayFailingClosed(from: nil) == .removedStale(reason: "the app holds no mc-relay"))
        #expect(!FileManager.default.fileExists(atPath: installed))
        // Nothing there to remove is fine too.
        #expect(root.paths.installRelayFailingClosed(from: root.bundled.appendingPathExtension("missing"))
            == .removedStale(reason: "the app holds no mc-relay"))
        // A copy that fails (a source over the limit): the old copy goes.
        #expect(root.paths.installRelayFailingClosed(from: root.bundled) == .installed)
        let huge = root.bundled.deletingLastPathComponent().appendingPathComponent("huge-relay")
        FileManager.default.createFile(atPath: huge.path, contents: Data(count: HostPaths.maxHelperBytes + 1), attributes: [.posixPermissions: 0o755])
        guard case .removedStale = root.paths.installRelayFailingClosed(from: huge) else { Issue.record("not removed"); return }
        #expect(!FileManager.default.fileExists(atPath: installed))
        // What cannot be removed (a directory at the path) is reported as failed.
        try FileManager.default.createDirectory(atPath: installed + "/inside", withIntermediateDirectories: true)
        guard case .failed = root.paths.installRelayFailingClosed(from: root.bundled) else { Issue.record("not failed"); return }
    }
}
