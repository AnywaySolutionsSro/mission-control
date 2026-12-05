import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// S18: applying a config change writes every backup first, then each file atomically with
/// its mode; all files or none; undo restores only what is still as written.
@Suite struct ConfigWriterTests {
    typealias F = ConfigChangeFixtures
    static let at = Date(timeIntervalSince1970: 1_800_000_000)
    static let id = UUID(uuidString: "1A2B3C4D-0000-4000-8000-000000000002")!

    func folder(_ home: DoctorHome) -> URL {
        home.backups.folder(for: Self.id, at: Self.at)
    }

    @Test func applyBacksUpThenWritesAtomicallyAndKeepsTheMode() throws {
        try DoctorHome.with { home in
            try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: home.settings.path)
            let old = try #require(F.read(home.settings))
            let plan = try home.build(F.threeFiles())
            try ConfigWriter().apply(plan, backups: home.backups, folder: folder(home), messageId: Self.id, at: Self.at)
            #expect(F.read(home.settings) == F.disabled(old, "tracker"))
            #expect(F.read(home.agentsMd) == "# Agents\nUse the test suite.\n")
            #expect(F.read(folder(home).appendingPathComponent("0-settings.json")) == old)
            #expect(!FileManager.default.fileExists(atPath: folder(home).appendingPathComponent("1-AGENTS.md").path))
            #expect(F.mode(home.settings.path) == 0o640)
            #expect(F.mode(home.agentsMd.path) == 0o644)
            #expect(F.mode(folder(home).path) == 0o700)
            #expect(F.mode(folder(home).appendingPathComponent("0-settings.json").path) == 0o600)
            #expect(home.backups.manifest(in: folder(home)) == ConfigBackups.Manifest(messageId: Self.id, appliedAt: Self.at, undone: false))
            // No temporary sibling is left.
            let siblings = try FileManager.default.contentsOfDirectory(atPath: home.settings.deletingLastPathComponent().path)
            #expect(!siblings.contains { $0.hasSuffix(".tmp") })
        }
    }

    @Test func anExecutableNewFileIsWrittenSevenFiftyFive() throws {
        try DoctorHome.with { home in
            let plan = try home.build(F.request(F.file("agents-md", content: "x\n")))
            let wire = plan[0].wire
            let executable = PlannedChange(
                path: plan[0].path, old: nil, new: plan[0].new, mode: 0o755,
                wire: ConfigFileChange(target: wire.target, displayPath: wire.displayPath, isNew: true, executable: true,
                                       diff: wire.diff, baseSHA256: nil, newSHA256: wire.newSHA256))
            try ConfigWriter().apply([executable], backups: home.backups, folder: folder(home), messageId: Self.id, at: Self.at)
            #expect(F.mode(home.agentsMd.path) == 0o755)
        }
    }

    @Test func aFileThatChangedSinceTheDiffIsNeverWritten() throws {
        try DoctorHome.with { home in
            let plan = try home.build(F.threeFiles())
            let handle = try FileHandle(forWritingTo: home.settings)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(" ".utf8))
            try handle.close()
            #expect(throws: ConfigWriter.Failure.changedSince("~/.claude/settings.json")) {
                try ConfigWriter().apply(plan, backups: home.backups, folder: folder(home), messageId: Self.id, at: Self.at)
            }
            #expect(!FileManager.default.fileExists(atPath: home.agentsMd.path))
            #expect(!FileManager.default.fileExists(atPath: folder(home).path))
        }
    }

    @Test func aFailureHalfWayRestoresWhatWasWritten() throws {
        try DoctorHome.with { home in
            let old = try #require(F.read(home.settings))
            let plan = try home.build(F.threeFiles())
            // The project's folder takes no new file: the second write fails.
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: home.project.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.project.path) }
            #expect(throws: ConfigWriter.Failure.writeFailed("~/code/demo/AGENTS.md")) {
                try ConfigWriter().apply(plan, backups: home.backups, folder: folder(home), messageId: Self.id, at: Self.at)
            }
            #expect(F.read(home.settings) == old)
            #expect(!FileManager.default.fileExists(atPath: folder(home).path))
        }
    }

    @Test func aFailureAfterANewFileRemovesIt() throws {
        try DoctorHome.with { home in
            let plan = try home.build(F.request(
                F.file("agents-md", content: "a\n"), F.file("claude-user-settings", edits: [F.disable("b")])))
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: home.settings.deletingLastPathComponent().path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.settings.deletingLastPathComponent().path) }
            #expect(throws: ConfigWriter.Failure.writeFailed("~/.claude/settings.json")) {
                try ConfigWriter().apply(plan, backups: home.backups, folder: folder(home), messageId: Self.id, at: Self.at)
            }
            #expect(!FileManager.default.fileExists(atPath: home.agentsMd.path))
        }
    }

    @Test func aBackupThatCannotBeWrittenStopsEverything() throws {
        try DoctorHome.with { home in
            let old = try #require(F.read(home.settings))
            let plan = try home.build(F.threeFiles())
            try FileManager.default.createDirectory(at: home.backupsRoot.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: home.backupsRoot)
            #expect(throws: ConfigWriter.Failure.backupFailed) {
                try ConfigWriter().apply(plan, backups: home.backups, folder: folder(home), messageId: Self.id, at: Self.at)
            }
            #expect(F.read(home.settings) == old && !FileManager.default.fileExists(atPath: home.agentsMd.path))
            // A folder another change holds is never written over, nor removed.
            try FileManager.default.removeItem(at: home.backupsRoot)
            try home.backups.create(folder(home))
            #expect(throws: ConfigWriter.Failure.backupFailed) {
                try ConfigWriter().apply(plan, backups: home.backups, folder: folder(home), messageId: Self.id, at: Self.at)
            }
            #expect(FileManager.default.fileExists(atPath: folder(home).path))
        }
    }

    @Test func undoIsAllOrNoneAndRemovesANewFile() throws {
        try DoctorHome.with { home in
            let old = try #require(F.read(home.settings))
            let plan = try home.build(F.threeFiles())
            let writer = ConfigWriter()
            try writer.apply(plan, backups: home.backups, folder: folder(home), messageId: Self.id, at: Self.at)
            let applied = try #require(F.read(home.settings))
            try Data("# Notes, edited by hand\n".utf8).write(to: home.claudeMd)
            #expect(throws: ConfigWriter.Failure.changedSince("~/code/demo/CLAUDE.md")) {
                try writer.undo(plan, backups: home.backups, folder: folder(home))
            }
            #expect(F.read(home.settings) == applied && FileManager.default.fileExists(atPath: home.agentsMd.path))
            try Data("# Notes\n".utf8).write(to: home.claudeMd)
            try writer.undo(plan, backups: home.backups, folder: folder(home))
            #expect(F.read(home.settings) == old)
            #expect(!FileManager.default.fileExists(atPath: home.agentsMd.path) && !FileManager.default.fileExists(atPath: home.claudeMd.path))
        }
    }

    @Test func undoFailsWhenTheBackupIsGoneOrAFileCannotBeWrittenAndPutsBackWhatItRestored() throws {
        try DoctorHome.with { home in
            let plan = try home.build(F.threeFiles())
            let writer = ConfigWriter()
            try writer.apply(plan, backups: home.backups, folder: folder(home), messageId: Self.id, at: Self.at)
            let applied = try #require(F.read(home.settings))
            let backup = try #require(F.read(folder(home).appendingPathComponent("0-settings.json")))
            try FileManager.default.removeItem(at: folder(home).appendingPathComponent("0-settings.json"))
            #expect(throws: ConfigWriter.Failure.backupFailed) { try writer.undo(plan, backups: home.backups, folder: folder(home)) }
            try home.backups.write(Data(backup.utf8), named: "0-settings.json", in: folder(home))
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: home.project.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.project.path) }
            #expect(throws: ConfigWriter.Failure.writeFailed("~/code/demo/AGENTS.md")) {
                try writer.undo(plan, backups: home.backups, folder: folder(home))
            }
            // The settings were restored first, then given the change's content back.
            #expect(F.read(home.settings) == applied)
        }
    }

    /// An agent that rewrites a file between the first check and the rename: the hash is
    /// checked again just before each rename.
    @Test func aFileRewrittenDuringTheApplyIsNotOverwritten() throws {
        try DoctorHome.with { home in
            let plan = try home.build(F.request(F.file("claude-user-settings", edits: [F.disable("a")])))
            // The same file twice: once the first is written, the second no longer has its base.
            let twice = [plan[0], PlannedChange(path: plan[0].path, old: plan[0].old, new: Data("{}".utf8), mode: 0o644, wire: plan[0].wire)]
            let old = try #require(F.read(home.settings))
            #expect(throws: ConfigWriter.Failure.changedSince("~/.claude/settings.json")) {
                try ConfigWriter().apply(twice, backups: home.backups, folder: folder(home), messageId: Self.id, at: Self.at)
            }
            #expect(F.read(home.settings) == old && !FileManager.default.fileExists(atPath: folder(home).path))
        }
    }

    @Test func temporaryFilesAnEarlierWriteLeftAreSwept() throws {
        try DoctorHome.with { home in
            let ours = ".settings.json.octopod-0123abcd.tmp"
            let kept = [".settings.json.octopod-4567ABCD.tmp", ".settings.json.octopod-xyz.tmp", ".other.json.octopod-0123abcd.tmp",
                        ".settings.json.octopod-0123abcd.tmpx"]
            for name in [ours] + kept { try home.write(".claude/" + name, "left") }
            let plan = try home.build(F.request(F.file("claude-user-settings", edits: [F.disable("a")])))
            try ConfigWriter().apply(plan, backups: home.backups, folder: folder(home), messageId: Self.id, at: Self.at)
            let names = try FileManager.default.contentsOfDirectory(atPath: home.home.appendingPathComponent(".claude").path)
            #expect(!names.contains(ours))
            #expect(kept.filter { !names.contains($0) } == [])
        }
    }

    @Test func noTestEverWritesOutsideItsTemporaryHome() throws {
        // In a test process the writer's guard is the account's real home…
        let guarded = try #require(ConfigWriter().guardedHome)
        #expect(guarded == ConfigWriter.accountHome())
        #expect(ConfigWriter.isTestProcess(name: "xctest", bundles: []))
        #expect(ConfigWriter.isTestProcess(name: "app", bundles: ["/x/OctopodPackageTests.xctest"]))
        #expect(!ConfigWriter.isTestProcess(name: "Octopod", bundles: ["/Applications/Octopod.app"]))
        // …and a writer guarding a home refuses every path in it, before reading anything.
        try DoctorHome.with { home in
            let plan = try home.build(F.threeFiles())
            let before = home.snapshot()
            #expect(throws: ConfigWriter.Failure.writeFailed("~/.claude/settings.json")) {
                try ConfigWriter(guardedHome: home.home.path).apply(plan, backups: home.backups, folder: folder(home), messageId: Self.id, at: Self.at)
            }
            #expect(throws: ConfigWriter.Failure.writeFailed("~/.claude/settings.json")) {
                try ConfigWriter(guardedHome: home.home.path).undo(plan, backups: home.backups, folder: folder(home))
            }
            #expect(home.snapshot() == before)
            #expect(ConfigWriter(guardedHome: nil).guardedHome == nil)
        }
    }

    @Test func filesAreReadOnlyWhenRegularAndSmallEnough() throws {
        try DoctorHome.with { home in
            #expect(ConfigWriter.readRegular(home.project.path, maxBytes: 10) == nil)
            #expect(ConfigWriter.readRegular(home.settings.path, maxBytes: 10) == nil)
            #expect(ConfigWriter.readRegular(home.home.appendingPathComponent(".codex/hooks/link-to-ssh").path, maxBytes: 1 << 20) == nil)
            #expect(ConfigWriter.sha256(nil) == nil)
            #expect(!ConfigWriter.replace(home.base.appendingPathComponent("no/such/file").path, with: Data(), mode: 0o644))
            let target = home.base.appendingPathComponent("folder")
            try FileManager.default.createDirectory(at: target.appendingPathComponent("inside"), withIntermediateDirectories: true)
            #expect(!ConfigWriter.replace(target.path, with: Data("x".utf8), mode: 0o644))
        }
    }
}
