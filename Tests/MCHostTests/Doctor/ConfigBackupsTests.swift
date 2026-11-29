import Foundation
import Testing
@testable import MCHost

/// S18: the backups of config changes live in the app's own folder, one folder per change.
@Suite struct ConfigBackupsTests {
    typealias F = ConfigChangeFixtures
    static let date = Date(timeIntervalSince1970: 1_800_000_000)
    static let id = UUID(uuidString: "1A2B3C4D-0000-4000-8000-000000000001")!

    @Test func aFolderIsNamedByItsTimeAndItsIdAndNothingElseIsOne() throws {
        let name = ConfigBackups.name(for: Self.id, at: Self.date)
        #expect(name == "2027-01-15T08-00-00Z-1a2b3c4d")
        let backups = ConfigBackups(root: URL(fileURLWithPath: "/nowhere/config-backups"))
        #expect(backups.folder(for: Self.id, at: Self.date).lastPathComponent == name)
        #expect(backups.folder(named: name)?.path == "/nowhere/config-backups/" + name)
        #expect(ConfigBackups.date(of: name) == Self.date)
        for bad in ["", "..", "../x", name + "/..", "2027-01-15T08-00-00Z-1A2B3C4D", "2027-01-15T08-00-00Z-1a2b3c4", "x" + name] {
            #expect(backups.folder(named: bad) == nil, "\(bad)")
        }
    }

    @Test func foldersAreSevenHundredFilesSixHundredAndNeverWrittenTwice() throws {
        try DoctorHome.with { home in
            let backups = home.backups
            let folder = backups.folder(for: Self.id, at: Self.date)
            try backups.create(folder)
            #expect(F.mode(home.backupsRoot.path) == 0o700 && F.mode(folder.path) == 0o700)
            #expect(throws: ConfigBackups.Failure.exists) { try backups.create(folder) }
            try backups.write(Data("old".utf8), named: "0-settings.json", in: folder)
            #expect(F.mode(folder.appendingPathComponent("0-settings.json").path) == 0o600)
            #expect(backups.read(named: "0-settings.json", in: folder) == Data("old".utf8))
            #expect(backups.read(named: "missing", in: folder) == nil)
            #expect(throws: ConfigBackups.Failure.notWritten) { try backups.write(Data(), named: "0-settings.json", in: folder) }
            let record = ConfigBackups.Manifest(messageId: Self.id, appliedAt: Self.date, undone: false)
            #expect(backups.manifest(in: folder) == nil)
            try backups.save(record, in: folder)
            #expect(backups.manifest(in: folder) == record)
            #expect(F.mode(folder.appendingPathComponent(ConfigBackups.manifestName).path) == 0o600)
            try backups.save(ConfigBackups.Manifest(messageId: Self.id, appliedAt: Self.date, undone: true), in: folder)
            #expect(backups.manifest(in: folder)?.undone == true)
        }
    }

    @Test func aRootThatIsNotAFolderOrCannotBeWrittenFails() throws {
        try DoctorHome.with { home in
            try FileManager.default.createDirectory(at: home.backupsRoot.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("a file".utf8).write(to: home.backupsRoot)
            let folder = home.backups.folder(for: Self.id, at: Self.date)
            #expect(throws: ConfigBackups.Failure.notWritten) { try home.backups.create(folder) }
            #expect(throws: ConfigBackups.Failure.notWritten) {
                try home.backups.save(ConfigBackups.Manifest(messageId: Self.id, appliedAt: Self.date, undone: false), in: folder)
            }
            let readOnly = ConfigBackups(root: URL(fileURLWithPath: "/System/config-backups"))
            #expect(throws: ConfigBackups.Failure.notWritten) { try readOnly.create(readOnly.folder(for: Self.id, at: Self.date)) }
        }
    }

    @Test func pruningRemovesOnlyFoldersOlderThanThirtyDays() throws {
        try DoctorHome.with { home in
            let backups = home.backups
            let old = backups.folder(for: Self.id, at: Self.date)
            let recent = backups.folder(for: Self.id, at: Self.date.addingTimeInterval(20 * 86_400))
            try backups.create(old)
            try backups.create(recent)
            try Data("kept".utf8).write(to: home.backupsRoot.appendingPathComponent("notes.txt"))
            backups.prune(now: Self.date.addingTimeInterval(ConfigBackups.keptFor + 1))
            #expect(!FileManager.default.fileExists(atPath: old.path))
            #expect(FileManager.default.fileExists(atPath: recent.path))
            #expect(FileManager.default.fileExists(atPath: home.backupsRoot.appendingPathComponent("notes.txt").path))
            ConfigBackups(root: home.base.appendingPathComponent("none")).prune(now: Self.date)
        }
    }
}
