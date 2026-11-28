import Foundation
import MCHost
import Testing
@testable import MCUI

/// The entry point moves the pre-rename data folder before the app uses it.
@Suite struct LaunchFolderTests {
    private func makeSupport() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mc-launch-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func movesTheOldFolderAndLogsIt() throws {
        let support = try makeSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        try FileManager.default.createDirectory(
            at: DataFolderMigration.legacyFolder(in: support), withIntermediateDirectories: true)
        var lines: [String] = []
        let options = LaunchOptions(hostOnly: false, hostRoot: nil, ignoredVariables: ["MC_HOST_ROOT"])
            .withStandardFolder(support: support) { lines.append($0) }
        #expect(options.hostRoot == DataFolderMigration.currentFolder(in: support))
        #expect(options.paths.root == DataFolderMigration.currentFolder(in: support))
        #expect(options.ignoredVariables == ["MC_HOST_ROOT"])
        #expect(!options.hostOnly)
        #expect(lines == [DataFolderMigration.Outcome.moved.message])
    }

    @Test func aFreshInstallLogsNothing() throws {
        let support = try makeSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        var lines: [String] = []
        let options = LaunchOptions(hostOnly: true, hostRoot: nil, tmuxServer: "t1")
            .withStandardFolder(support: support) { lines.append($0) }
        #expect(options.hostRoot == DataFolderMigration.currentFolder(in: support))
        #expect(options.tmuxServer == "t1")
        #expect(options.hostOnly)
        #expect(lines.isEmpty)
    }

    @Test func aGivenFolderIsLeftAsItIs() throws {
        let support = try makeSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        try FileManager.default.createDirectory(
            at: DataFolderMigration.legacyFolder(in: support), withIntermediateDirectories: true)
        let given = LaunchOptions(hostOnly: true, hostRoot: URL(fileURLWithPath: "/tmp/mc-given"))
        #expect(given.withStandardFolder(support: support) { _ in Issue.record("nothing to log") } == given)
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: DataFolderMigration.legacyFolder(in: support).path, isDirectory: &isDirectory))
        #expect(isDirectory.boolValue)
    }
}
