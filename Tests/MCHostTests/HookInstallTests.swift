import Darwin
import Foundation
import Testing
@testable import MCHost

/// A temporary host root with a fake bundled `mc-hook`; removed by `cleanUp()`.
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
        bundled = bundle.appendingPathComponent("mc-hook")
        try writeBundled("#!/bin/sh\necho v1\n")
    }

    func writeBundled(_ text: String) throws {
        try Data(text.utf8).write(to: bundled)
        chmod(bundled.path, 0o755)
    }

    func cleanUp() {
        chmod(paths.installedHook.path, 0o600)
        try? FileManager.default.removeItem(at: base)
    }

    func info(_ path: String) -> stat {
        var info = stat()
        lstat(path, &info)
        return info
    }
}

@Suite struct HookInstallTests {
    @Test func installsACopyInAPrivateDirectory() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        #expect(try root.paths.installHook(from: root.bundled))
        #expect(root.paths.installedHook.path == root.paths.root.path + "/bin/mc-hook")
        #expect(try Data(contentsOf: root.paths.installedHook) == Data(contentsOf: root.bundled))
        let hook = root.info(root.paths.installedHook.path)
        #expect(hook.st_mode & S_IFMT == S_IFREG)
        #expect(hook.st_mode & 0o7777 == 0o755)
        #expect(hook.st_uid == getuid())
        let dir = root.info(root.paths.binDir.path)
        #expect(dir.st_mode & 0o777 == 0o700)
        #expect(dir.st_uid == getuid())
        #expect(!FileManager.default.fileExists(atPath: root.paths.installedHook.path + ".tmp"))
    }

    @Test func theInstalledCopyRunsAfterTheBundleIsGone() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        try root.paths.installHook(from: root.bundled)
        try FileManager.default.removeItem(at: root.bundled)
        let process = Process()
        process.executableURL = root.paths.installedHook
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
        try root.paths.installHook(from: root.bundled)
        let before = root.info(root.paths.installedHook.path).st_ino
        #expect(try !root.paths.installHook(from: root.bundled))
        #expect(root.info(root.paths.installedHook.path).st_ino == before)
    }

    @Test func aChangedHookReplacesTheCopy() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        try root.paths.installHook(from: root.bundled)
        try root.writeBundled("#!/bin/sh\necho v2\n")
        #expect(try root.paths.installHook(from: root.bundled))
        #expect(try String(contentsOf: root.paths.installedHook, encoding: .utf8) == "#!/bin/sh\necho v2\n")
        #expect(root.info(root.paths.installedHook.path).st_mode & 0o7777 == 0o755)
    }

    @Test func aWrongModeIsRepaired() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        try root.paths.installHook(from: root.bundled)
        chmod(root.paths.installedHook.path, 0o777)
        #expect(try root.paths.installHook(from: root.bundled))
        #expect(root.info(root.paths.installedHook.path).st_mode & 0o7777 == 0o755)
    }

    @Test func aSymlinkInTheWayIsRefusedAndLeftAlone() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        try FileManager.default.createDirectory(at: root.paths.binDir, withIntermediateDirectories: false)
        chmod(root.paths.binDir.path, 0o700)
        let elsewhere = root.base.appendingPathComponent("elsewhere")
        try Data("keep".utf8).write(to: elsewhere)
        symlink(elsewhere.path, root.paths.installedHook.path)
        #expect(throws: HostPathsError.refusedFile(root.paths.installedHook.path)) {
            try root.paths.installHook(from: root.bundled)
        }
        #expect(root.info(root.paths.installedHook.path).st_mode & S_IFMT == S_IFLNK)
        #expect(try String(contentsOf: elsewhere, encoding: .utf8) == "keep")
    }

    @Test func aDirectoryInTheWayIsRefused() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        try FileManager.default.createDirectory(at: root.paths.installedHook, withIntermediateDirectories: true)
        chmod(root.paths.binDir.path, 0o700)
        #expect(throws: HostPathsError.refusedFile(root.paths.installedHook.path)) {
            try root.paths.installHook(from: root.bundled)
        }
    }

    @Test func anUnreadableFileInTheWayIsRefused() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        try root.paths.installHook(from: root.bundled)
        try root.writeBundled("#!/bin/sh\necho v2\n")
        chmod(root.paths.installedHook.path, 0o000)
        #expect(throws: HostPathsError.refusedFile(root.paths.installedHook.path)) {
            try root.paths.installHook(from: root.bundled)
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
            try root.paths.installHook(from: root.bundled)
        }
    }

    @Test func aMissingOrOversizedSourceIsUnreadable() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        let missing = root.base.appendingPathComponent("missing")
        #expect(throws: HostPathsError.unreadableSource(missing.path)) {
            try root.paths.installHook(from: missing)
        }
        let huge = root.base.appendingPathComponent("huge")
        #expect(FileManager.default.createFile(atPath: huge.path, contents: nil))
        truncate(huge.path, off_t(HostPaths.maxHookBytes + 1))
        #expect(throws: HostPathsError.unreadableSource(huge.path)) {
            try root.paths.installHook(from: huge)
        }
        #expect(!FileManager.default.fileExists(atPath: root.paths.installedHook.path))
    }

    @Test func aStaleTemporaryFileIsReplaced() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        try FileManager.default.createDirectory(at: root.paths.binDir, withIntermediateDirectories: false)
        chmod(root.paths.binDir.path, 0o700)
        try Data("half".utf8).write(to: URL(fileURLWithPath: root.paths.installedHook.path + ".tmp"))
        #expect(try root.paths.installHook(from: root.bundled))
        #expect(!FileManager.default.fileExists(atPath: root.paths.installedHook.path + ".tmp"))
    }

    @Test func aTemporaryPathThatCannotBeCreatedFails() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        let temp = root.paths.installedHook.path + ".tmp"
        try FileManager.default.createDirectory(atPath: temp, withIntermediateDirectories: true)
        chmod(root.paths.binDir.path, 0o700)
        #expect(throws: HostPathsError.writeFailed(temp)) {
            try root.paths.installHook(from: root.bundled)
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

@Suite struct RewriteSettingsTests {
    @Test func rewritesAnExistingSessionsSettings() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        let old = try WorkerSettings.make(hookBinary: root.bundled)
        let url = try root.paths.writeSettings(old, sessionId: "s-1")
        let new = try WorkerSettings.make(hookBinary: root.paths.installedHook)
        #expect(try root.paths.rewriteSettings(new, sessionId: "s-1"))
        #expect(try Data(contentsOf: url) == new)
        #expect(root.info(url.path).st_mode & 0o7777 == 0o600)
        #expect(!FileManager.default.fileExists(atPath: url.path + ".tmp"))
        #expect(try !root.paths.rewriteSettings(new, sessionId: "s-1"))
    }

    @Test func aSessionWithoutSettingsGetsNone() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        #expect(try !root.paths.rewriteSettings(Data("{}".utf8), sessionId: "s-2"))
        #expect(!FileManager.default.fileExists(atPath: root.paths.settingsDir.appendingPathComponent("s-2.json").path))
    }

    @Test func refusesASymlinkAndAnInvalidId() throws {
        let root = try InstallRoot()
        defer { root.cleanUp() }
        let link = root.paths.settingsDir.appendingPathComponent("s-3.json")
        symlink(root.bundled.path, link.path)
        #expect(throws: HostPathsError.refusedFile(link.path)) {
            try root.paths.rewriteSettings(Data("{}".utf8), sessionId: "s-3")
        }
        #expect(throws: HostPathsError.invalidSessionId) {
            try root.paths.rewriteSettings(Data("{}".utf8), sessionId: "../x")
        }
    }
}
