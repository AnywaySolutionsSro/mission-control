import Darwin
import Foundation
import Synchronization
import Testing
@testable import MCHost

/// A temporary directory, removed by `cleanUp()`.
struct TempDir {
    let url: URL

    init() throws {
        url = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-res-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func file(_ name: String) -> URL { url.appendingPathComponent(name) }

    func cleanUp() {
        chmod(url.path, 0o755)
        try? FileManager.default.removeItem(at: url)
    }

    static func mode(_ url: URL) -> mode_t {
        var info = stat()
        lstat(url.path, &info)
        return info.st_mode & 0o7777
    }
}

/// A boot time the test can change.
final class BootClock: Sendable {
    private let value = Mutex<Date?>(Date(timeIntervalSince1970: 1_790_000_000))
    var now: Date? { value.withLock { $0 } }
    func set(_ date: Date?) { value.withLock { $0 = date } }
}

@Suite struct RunMarkerTests {
    @Test func theFirstRunIsClean() throws {
        let dir = try TempDir()
        defer { dir.cleanUp() }
        #expect(RunMarker(url: dir.file("run.json"), bootTime: { nil }).previousCause() == .clean)
    }

    @Test func aRunThatNeverQuitIsACrashAndACleanQuitIsClean() throws {
        let dir = try TempDir()
        defer { dir.cleanUp() }
        let boot = BootClock()
        let marker = RunMarker(url: dir.file("run.json"), bootTime: { boot.now })
        try marker.markRunning()
        #expect(TempDir.mode(dir.file("run.json")) == 0o600)
        #expect(marker.previousCause() == .hostCrash)
        try marker.markClean()
        #expect(marker.previousCause() == .clean)
        // Another boot since: the Mac restarted, whatever the flag says.
        boot.set(Date(timeIntervalSince1970: 1_790_100_000))
        #expect(marker.previousCause() == .reboot)
        try marker.markRunning()
        boot.set(Date(timeIntervalSince1970: 1_790_100_002))
        #expect(marker.previousCause() == .hostCrash)
    }

    @Test func anUnknownBootTimeFallsBackToTheFlag() {
        #expect(RunMarker.cause(previous: .init(running: true, bootTime: nil), currentBoot: 5) == .hostCrash)
        #expect(RunMarker.cause(previous: .init(running: false, bootTime: 5), currentBoot: nil) == .clean)
    }

    @Test func anUnreadableMarkerIsACrash() throws {
        let dir = try TempDir()
        defer { dir.cleanUp() }
        let url = dir.file("run.json")
        let marker = RunMarker(url: url, bootTime: { nil })
        try Data("not json".utf8).write(to: url)
        #expect(marker.previousCause() == .hostCrash)
        try Data(repeating: 0x20, count: RunMarker.maxBytes + 1).write(to: url)
        #expect(marker.previousCause() == .hostCrash)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: "/etc/hosts")
        #expect(marker.previousCause() == .hostCrash)
    }

    @Test func writingIntoAMissingFolderFails() {
        let marker = RunMarker(url: URL(fileURLWithPath: "/nonexistent-mc/run.json"), bootTime: { nil })
        #expect(throws: HostPathsError.self) { try marker.markClean() }
    }

    @Test func theKernelBootTimeIsInThePast() throws {
        let boot = try #require(RunMarker.kernelBootTime())
        #expect(boot < Date())
        #expect(RunMarker.kernelBootTime(name: "kern.no-such-thing") == nil)
        #expect(RunMarker(url: URL(fileURLWithPath: "/x")).bootTime() != nil)
    }

    @Test func theFilesLiveInTheHostFolder() {
        let paths = HostPaths(root: URL(fileURLWithPath: "/h"))
        #expect(paths.runMarker.path == "/h/run-state.json")
        #expect(paths.resilienceConfig.path == "/h/resilience.json")
    }
}

@Suite struct ResilienceConfigTests {
    @Test func theDefaultsKeepAwakeOnly() {
        let config = ResilienceConfig()
        #expect(config.keepAwake)
        #expect(!config.autoResume)
        #expect(!config.relaunchAfterCrash)
    }

    @Test func savesPrivatelyAndLoadsBack() throws {
        let dir = try TempDir()
        defer { dir.cleanUp() }
        let url = dir.file("resilience.json")
        #expect(ResilienceConfig.load(from: url) == ResilienceConfig())
        let edited = ResilienceConfig(keepAwake: false, autoResume: true, relaunchAfterCrash: true)
        try edited.save(to: url)
        #expect(TempDir.mode(url) == 0o600)
        #expect(ResilienceConfig.load(from: url) == edited)
    }

    @Test func missingKeysKeepTheirDefaultsAndBadFilesReadAsDefaults() throws {
        let dir = try TempDir()
        defer { dir.cleanUp() }
        let url = dir.file("resilience.json")
        try Data(#"{"autoResume":true}"#.utf8).write(to: url)
        #expect(ResilienceConfig.load(from: url) == ResilienceConfig(autoResume: true))
        try Data(#"{"keepAwake":false}"#.utf8).write(to: url)
        #expect(ResilienceConfig.load(from: url) == ResilienceConfig(keepAwake: false))
        try Data(#"{"keepAwake":"yes"}"#.utf8).write(to: url)
        #expect(ResilienceConfig.load(from: url) == ResilienceConfig())
        try Data(repeating: 0x20, count: ResilienceConfig.maxBytes + 1).write(to: url)
        #expect(ResilienceConfig.load(from: url) == ResilienceConfig())
    }
}

@Suite struct RelaunchAgentTests {
    static let executable = URL(fileURLWithPath: "/Applications/AI Mission Control.app/Contents/MacOS/MissionControl")

    @Test(arguments: ["com.anyway.mission-control", "a.b"])
    func plainBundleIdentifiersMakeALabel(_ id: String) throws {
        let agent = try #require(RelaunchAgent(directory: URL(fileURLWithPath: "/d"), bundleIdentifier: id))
        #expect(agent.label == id + ".relaunch")
        #expect(agent.url.path == "/d/\(id).relaunch.plist")
    }

    @Test(arguments: ["", "ab", "nodots", ".a.b", "a.b.", "a.b/c", "a b.c", "a.b\u{0}", String(repeating: "a.", count: 101)])
    func otherIdentifiersAreRefused(_ id: String) {
        #expect(RelaunchAgent(directory: URL(fileURLWithPath: "/d"), bundleIdentifier: id) == nil)
    }

    @Test func theStandardAgentLivesInTheUsersLaunchAgents() throws {
        #expect(RelaunchAgent.standard(bundleIdentifier: nil) == nil)
        let agent = try #require(RelaunchAgent.standard(bundleIdentifier: "a.b", home: "/Users/me"))
        #expect(agent.directory.path == "/Users/me/Library/LaunchAgents")
        #expect(RelaunchAgent.standard(bundleIdentifier: "a.b")?.directory.path.hasSuffix("/Library/LaunchAgents") == true)
    }

    @Test func onlyAnExecutableInsideAnAppBundleIsAccepted() {
        #expect(RelaunchAgent.validatedExecutable(Self.executable) == Self.executable)
        #expect(RelaunchAgent.validatedExecutable(nil) == nil)
        #expect(RelaunchAgent.validatedExecutable(URL(fileURLWithPath: "/usr/bin/MissionControl")) == nil)
        #expect(RelaunchAgent.validatedExecutable(URL(fileURLWithPath: "/A.app/Contents/MacOS/x\ny")) == nil)
        let long = "/" + String(repeating: "a", count: 1_024) + ".app/Contents/MacOS/x"
        #expect(RelaunchAgent.validatedExecutable(URL(fileURLWithPath: long)) == nil)
    }

    @Test func thePlistRelaunchesOnlyAfterAFailedExit() throws {
        let agent = try #require(RelaunchAgent(directory: URL(fileURLWithPath: "/d"), bundleIdentifier: "com.x.mc"))
        let data = try agent.plist(executable: Self.executable)
        let plist = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["Label"] as? String == "com.x.mc.relaunch")
        #expect(plist["ProgramArguments"] as? [String] == [Self.executable.path])
        #expect(plist["RunAtLoad"] as? Bool == true)
        #expect((plist["KeepAlive"] as? [String: Bool])?["SuccessfulExit"] == false)
        #expect(plist["LimitLoadToSessionType"] as? String == "Aqua")
        #expect(plist["ThrottleInterval"] as? Int == 30)
        #expect(plist["AssociatedBundleIdentifiers"] as? [String] == ["com.x.mc"])
        #expect(throws: RelaunchAgentError.invalidExecutable) {
            try agent.plist(executable: URL(fileURLWithPath: "/usr/bin/true"))
        }
    }

    @Test func installsOnceAndRemoves() throws {
        let dir = try TempDir()
        defer { dir.cleanUp() }
        let agent = try #require(RelaunchAgent(directory: dir.file("LaunchAgents"), bundleIdentifier: "com.x.mc"))
        #expect(!agent.isInstalled)
        try agent.remove()
        try agent.install(executable: Self.executable)
        #expect(agent.isInstalled)
        #expect(TempDir.mode(agent.url) == 0o644)
        #expect(TempDir.mode(agent.directory) == 0o755)
        let first = try Data(contentsOf: agent.url)
        try agent.install(executable: Self.executable)
        let moved = URL(fileURLWithPath: "/Applications/Other.app/Contents/MacOS/MissionControl")
        try agent.install(executable: moved)
        #expect(try Data(contentsOf: agent.url) != first)
        try agent.remove()
        #expect(!agent.isInstalled)
    }

    @Test func refusesSymlinksAndForeignFolders() throws {
        let dir = try TempDir()
        defer { dir.cleanUp() }
        let real = dir.file("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: dir.file("link"), withDestinationURL: real)
        let linked = try #require(RelaunchAgent(directory: dir.file("link"), bundleIdentifier: "com.x.mc"))
        #expect(throws: RelaunchAgentError.insecureDirectory) { try linked.install(executable: Self.executable) }

        let missingParent = try #require(RelaunchAgent(directory: dir.file("a/b"), bundleIdentifier: "com.x.mc"))
        #expect(throws: RelaunchAgentError.insecureDirectory) { try missingParent.install(executable: Self.executable) }

        let open = dir.file("open")
        try FileManager.default.createDirectory(at: open, withIntermediateDirectories: true)
        chmod(open.path, 0o777)
        let shared = try #require(RelaunchAgent(directory: open, bundleIdentifier: "com.x.mc"))
        #expect(throws: RelaunchAgentError.insecureDirectory) { try shared.install(executable: Self.executable) }

        let agent = try #require(RelaunchAgent(directory: real, bundleIdentifier: "com.x.mc"))
        try FileManager.default.createSymbolicLink(atPath: agent.url.path, withDestinationPath: "/etc/hosts")
        #expect(throws: HostPathsError.refusedFile(agent.url.path)) { try agent.install(executable: Self.executable) }
        #expect(throws: HostPathsError.refusedFile(agent.url.path)) { try agent.remove() }
        #expect(!agent.isInstalled)
    }

    @Test func aFolderThatCannotChangeFailsTheRemoval() throws {
        let dir = try TempDir()
        defer { dir.cleanUp() }
        let agent = try #require(RelaunchAgent(directory: dir.url, bundleIdentifier: "com.x.mc"))
        try agent.install(executable: Self.executable)
        chmod(dir.url.path, 0o555)
        #expect(throws: HostPathsError.writeFailed(agent.url.path)) { try agent.remove() }
    }
}
