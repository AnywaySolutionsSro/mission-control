import Darwin
import Foundation
import MCSocket
import Testing
@testable import MCHost

/// A fresh `Application Support` stand-in; never the user's own.
private func makeSupport() throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("mc-migrate-" + UUID().uuidString.prefix(8))
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.resolvingSymlinksInPath()
}

private func makeFolder(_ url: URL, files: [String: String] = [:]) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    for (name, text) in files {
        try Data(text.utf8).write(to: url.appendingPathComponent(name))
    }
}

private func linkTarget(_ url: URL) -> String? {
    try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
}

private func isRealDirectory(_ url: URL) -> Bool {
    var info = stat()
    return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
}

private func read(_ url: URL) -> String? {
    (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) }
}

@Suite struct DataFolderMigrationTests {
    @Test func namesTheTwoFolders() {
        let support = URL(fileURLWithPath: "/tmp/support")
        #expect(DataFolderMigration.legacyFolder(in: support).path == "/tmp/support/MissionControl")
        #expect(DataFolderMigration.currentFolder(in: support).path == "/tmp/support/Octopod")
    }

    @Test func freshInstallUsesTheNewFolderAndTouchesNothing() throws {
        let support = try makeSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let result = DataFolderMigration.run(support: support)
        #expect(result.root == DataFolderMigration.currentFolder(in: support))
        #expect(result.outcome == .fresh)
        #expect(result.outcome.message == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: support.path).isEmpty)
    }

    @Test func onlyTheNewFolderIsUsedAsIs() throws {
        let support = try makeSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let new = DataFolderMigration.currentFolder(in: support)
        try makeFolder(new, files: ["config.json": "{}"])
        let result = DataFolderMigration.run(support: support)
        #expect(result.root == new)
        #expect(result.outcome == .current)
        #expect(result.outcome.message == nil)
        #expect(!FileManager.default.fileExists(atPath: DataFolderMigration.legacyFolder(in: support).path))
    }

    @Test func onlyTheOldFolderMovesWithEverythingInItAndLeavesALink() throws {
        let support = try makeSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let old = DataFolderMigration.legacyFolder(in: support)
        let files = [
            "mission-control.sqlite": "db", "mission-control.sqlite-wal": "wal", "mission-control.sqlite-shm": "shm",
            "config.json": "{}",
        ]
        try makeFolder(old, files: files)
        try makeFolder(old.appendingPathComponent("settings"), files: ["s.json": "hooks"])
        let before = try FileManager.default.attributesOfItem(atPath: old.path)[.systemFileNumber] as? Int

        let result = DataFolderMigration.run(support: support)

        let new = DataFolderMigration.currentFolder(in: support)
        #expect(result.root == new)
        #expect(result.outcome == .moved)
        #expect(result.outcome.message?.contains("moved") == true)
        #expect(isRealDirectory(new))
        // The same directory (a rename, never a copy), every file with it.
        #expect(try FileManager.default.attributesOfItem(atPath: new.path)[.systemFileNumber] as? Int == before)
        for (name, text) in files { #expect(read(new.appendingPathComponent(name)) == text) }
        // The old path still reaches everything: running sessions' settings name it.
        #expect(linkTarget(old) == "Octopod")
        #expect(read(old.appendingPathComponent("settings/s.json")) == "hooks")
        #expect(read(old.appendingPathComponent("mission-control.sqlite-wal")) == "wal")
    }

    @Test func secondRunFindsTheLinkAndDoesNothing() throws {
        let support = try makeSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        try makeFolder(DataFolderMigration.legacyFolder(in: support), files: ["a": "1"])
        _ = DataFolderMigration.run(support: support)
        let again = DataFolderMigration.run(support: support)
        #expect(again.root == DataFolderMigration.currentFolder(in: support))
        #expect(again.outcome == .alreadyMoved)
        #expect(again.outcome.message == nil)
        #expect(read(DataFolderMigration.legacyFolder(in: support).appendingPathComponent("a")) == "1")
    }

    @Test func bothPresentKeepsTheNewFolderAndLeavesTheOldAlone() throws {
        let support = try makeSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let old = DataFolderMigration.legacyFolder(in: support)
        let new = DataFolderMigration.currentFolder(in: support)
        try makeFolder(old, files: ["a": "old"])
        try makeFolder(new, files: ["a": "new"])
        let result = DataFolderMigration.run(support: support)
        #expect(result.root == new)
        #expect(result.outcome == .bothPresent)
        #expect(result.outcome.message?.contains("left") == true)
        #expect(isRealDirectory(old))
        #expect(read(old.appendingPathComponent("a")) == "old")
        #expect(read(new.appendingPathComponent("a")) == "new")
    }

    @Test func aPlaceholderLeftByAnInterruptedMoveIsReplaced() throws {
        let support = try makeSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let old = DataFolderMigration.legacyFolder(in: support)
        let new = DataFolderMigration.currentFolder(in: support)
        try makeFolder(old, files: ["a": "1"])
        try FileManager.default.createSymbolicLink(atPath: new.path, withDestinationPath: "Octopod")
        let result = DataFolderMigration.run(support: support)
        #expect(result.outcome == .moved)
        #expect(isRealDirectory(new))
        #expect(read(new.appendingPathComponent("a")) == "1")
    }

    @Test func anotherLinkAtTheNewPathCountsAsPresent() throws {
        let support = try makeSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let old = DataFolderMigration.legacyFolder(in: support)
        let new = DataFolderMigration.currentFolder(in: support)
        try makeFolder(old, files: ["a": "1"])
        try FileManager.default.createSymbolicLink(atPath: new.path, withDestinationPath: "/elsewhere")
        let result = DataFolderMigration.run(support: support)
        #expect(result.outcome == .bothPresent)
        #expect(linkTarget(new) == "/elsewhere")
        #expect(isRealDirectory(old))
    }

    @Test func somethingOtherThanAFolderAtTheOldPathIsIgnored() throws {
        let support = try makeSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let old = DataFolderMigration.legacyFolder(in: support)
        try Data("x".utf8).write(to: old)
        let result = DataFolderMigration.run(support: support)
        #expect(result.root == DataFolderMigration.currentFolder(in: support))
        #expect(result.outcome == .fresh)
        #expect(read(old) == "x")
    }

    @Test func aFailedMoveKeepsRunningOnTheOldFolder() throws {
        let support = try makeSupport()
        defer {
            chmod(support.path, 0o700)
            try? FileManager.default.removeItem(at: support)
        }
        let old = DataFolderMigration.legacyFolder(in: support)
        try makeFolder(old, files: ["a": "1"])
        #expect(chmod(support.path, 0o500) == 0)
        let result = DataFolderMigration.run(support: support)
        #expect(result.root == old)
        guard case .failed(let reason) = result.outcome else {
            Issue.record("expected a failure, got \(result.outcome)")
            return
        }
        #expect(!reason.isEmpty)
        #expect(result.outcome.message?.contains("still uses") == true)
        #expect(isRealDirectory(old))
        #expect(read(old.appendingPathComponent("a")) == "1")
    }

    @Test func theAtomicSwapAloneMovesTheFolder() throws {
        let support = try makeSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let old = DataFolderMigration.legacyFolder(in: support)
        try makeFolder(old, files: ["a": "1"])
        let ops = DataFolderMigration.FileOps.system.with(rename: { _, _ in errno = EPERM; return -1 })
        let result = DataFolderMigration.run(support: support, ops: ops)
        #expect(result.outcome == .moved)
        #expect(isRealDirectory(DataFolderMigration.currentFolder(in: support)))
        #expect(linkTarget(old) == "Octopod")
        #expect(read(old.appendingPathComponent("a")) == "1")
    }

    // MARK: Without the atomic swap

    @Test func withoutTheSwapItRenamesThenLinks() throws {
        let support = try makeSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let old = DataFolderMigration.legacyFolder(in: support)
        try makeFolder(old, files: ["a": "1"])
        let ops = DataFolderMigration.FileOps.system.with(swap: { _, _ in errno = ENOTSUP; return -1 })
        let result = DataFolderMigration.run(support: support, ops: ops)
        let new = DataFolderMigration.currentFolder(in: support)
        #expect(result.root == new)
        #expect(result.outcome == .moved)
        #expect(isRealDirectory(new))
        #expect(linkTarget(old) == "Octopod")
        #expect(read(old.appendingPathComponent("a")) == "1")
    }

    @Test func withoutTheSwapAFailedRenameKeepsTheOldFolder() throws {
        let support = try makeSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let old = DataFolderMigration.legacyFolder(in: support)
        try makeFolder(old, files: ["a": "1"])
        let ops = DataFolderMigration.FileOps.system
            .with(swap: { _, _ in errno = ENOTSUP; return -1 })
            .with(rename: { _, _ in errno = EXDEV; return -1 })
        let result = DataFolderMigration.run(support: support, ops: ops)
        #expect(result.root == old)
        #expect(result.outcome == .failed(String(cString: strerror(EXDEV))))
        #expect(isRealDirectory(old))
        #expect(!FileManager.default.fileExists(atPath: DataFolderMigration.currentFolder(in: support).path))
        #expect(linkTarget(DataFolderMigration.currentFolder(in: support)) == nil)
    }

    @Test func withoutTheSwapAMissingLinkPutsTheFolderBack() throws {
        let support = try makeSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let old = DataFolderMigration.legacyFolder(in: support)
        try makeFolder(old, files: ["a": "1"])
        var links = 0
        let ops = DataFolderMigration.FileOps.system
            .with(swap: { _, _ in errno = ENOTSUP; return -1 })
            .with(symlink: { target, path in
                links += 1
                // The placeholder is made; the link at the old path is refused.
                if links == 1 { return Darwin.symlink(target, path) }
                errno = EACCES
                return -1
            })
        let result = DataFolderMigration.run(support: support, ops: ops)
        #expect(result.root == old)
        #expect(result.outcome == .failed(String(cString: strerror(EACCES))))
        #expect(isRealDirectory(old))
        #expect(read(old.appendingPathComponent("a")) == "1")
    }

    @Test func outcomesExplainThemselves() {
        #expect(DataFolderMigration.Outcome.fresh.message == nil)
        #expect(DataFolderMigration.Outcome.moved.message
            == "data: moved the data folder MissionControl to Octopod; a link at the old path keeps running sessions working")
        #expect(DataFolderMigration.Outcome.bothPresent.message
            == "data: both MissionControl and Octopod exist; using Octopod, MissionControl is left as it is")
        #expect(DataFolderMigration.Outcome.failed("Permission denied").message
            == "data: could not move MissionControl to Octopod (Permission denied); the app still uses MissionControl")
    }
}

@Suite struct LegacyRootTests {
    @Test func theOldFolderIsAnAliasOnlyWhenItLeadsToTheNewOne() throws {
        let support = try makeSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        try makeFolder(DataFolderMigration.legacyFolder(in: support))
        _ = DataFolderMigration.run(support: support)
        let new = DataFolderMigration.currentFolder(in: support)
        #expect(DataFolderMigration.legacyAlias(of: new) == DataFolderMigration.legacyFolder(in: support))
    }

    @Test func noAliasForAnUnmovedOrOtherFolder() throws {
        let support = try makeSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let new = DataFolderMigration.currentFolder(in: support)
        try makeFolder(new)
        #expect(DataFolderMigration.legacyAlias(of: new) == nil)
        try makeFolder(DataFolderMigration.legacyFolder(in: support))
        #expect(DataFolderMigration.legacyAlias(of: new) == nil)
        #expect(DataFolderMigration.legacyAlias(of: support.appendingPathComponent("elsewhere")) == nil)
    }
}

/// What sessions and the Studio's `authorized_keys` line, written before the move, still name.
@Suite struct DataFolderMigrationReachTests {
    @Test func aSocketBoundBeforeTheMoveAnswersThroughTheOldPath() async throws {
        let support = try makeSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let old = DataFolderMigration.legacyFolder(in: support)
        try makeFolder(old)
        #expect(chmod(old.path, 0o700) == 0)
        // The host from before the update is still listening while the new build starts.
        let server = try UnixSocketServer(path: old.appendingPathComponent("control.sock").path) { connection in
            while let line = try? await connection.readLine() {
                try? await connection.write(line + Data("\n".utf8))
            }
        }
        try server.start()
        defer { server.stop() }

        #expect(DataFolderMigration.run(support: support).outcome == .moved)

        for path in [old.appendingPathComponent("control.sock").path,
                     DataFolderMigration.currentFolder(in: support).appendingPathComponent("control.sock").path] {
            let connection = try await UnixSocketClient.connect(path: path)
            try await connection.write(Data("ping\n".utf8))
            #expect(try await connection.readLine() == Data("ping".utf8))
            await connection.close()
        }
    }

    @Test func theRelayTheOldLineRunsIsTheInstalledRelay() throws {
        let support = try makeSupport()
        defer { try? FileManager.default.removeItem(at: support) }
        let old = DataFolderMigration.legacyFolder(in: support)
        try makeFolder(old.appendingPathComponent("bin"), files: ["mc-relay": "relay", "octopod-agentd": "broker"])
        let result = DataFolderMigration.run(support: support)
        let paths = HostPaths(root: result.root)
        // The peer check compares device and inode, so the old line's path still passes it.
        #expect(RelayPeerCheck.isSameFile(old.appendingPathComponent("bin/mc-relay").path, paths.installedRelay.path))
        #expect(read(old.appendingPathComponent("bin/octopod-agentd")) == "broker")
    }
}
