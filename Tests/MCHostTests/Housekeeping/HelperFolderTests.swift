import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The helper folders of sessions set aside (`LeftoverScanner.helperFolders`): what is not a
/// plain private folder, a folder looked at again before a removal, and a store that cannot
/// say which sessions were set aside.
@Suite(.timeLimit(.minutes(1)))
struct HelperFolderTests {
    /// A second host after the session `id` was ended twice from an untrusted folder: set aside.
    private func setAside(_ rig: DurableRig) async throws -> (DurableRig.Host, String) {
        let first = try await rig.host()
        let id = try await rig.startSession(on: first)
        try rig.store.saveProcess(nil, executable: nil, sessionId: id)
        rig.brokers.entries = [.invalid(folder: id)]
        let second = try await rig.host()
        _ = try BrokerTrustTests.untrustedFolder(id, in: rig)
        _ = await second.engine.handle(.retire(sessionId: id))
        #expect(await second.engine.handle(.retire(sessionId: id)) == [])
        #expect(try rig.store.setAsideSessions() == [id])
        return (second, id)
    }

    @Test func aHelperFolderIsLookedAtAgainBeforeItIsRemoved() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let (host, _) = try await setAside(rig)
        let scanner = await host.engine.currentScanner()
        let listed = try #require(scanner.helperFolders().first)
        let again = await scanner.current(listed)
        #expect(again?.item.path == listed.item.path)
        #expect(again?.cleanupClass == .needsReview)
    }

    @Test func whatIsNotAPlainPrivateFolderIsNeverTouchedOrIsLeftForReview() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let (host, _) = try await setAside(rig)
        // A file where the folder was: never touched.
        let file = DriveScripts.sessionId(81)
        try Data("x".utf8).write(to: rig.paths.root.appendingPathComponent("agents/\(file)"))
        try rig.store.setAside(sessionId: file, at: rig.clock.now)
        // A folder others may read: no scan would judge it, so it is the user's to review.
        let open = DriveScripts.sessionId(82)
        try FileManager.default.createDirectory(
            at: rig.paths.root.appendingPathComponent("agents/\(open)"), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755])
        try rig.store.setAside(sessionId: open, at: rig.clock.now)
        let found = await host.engine.currentScanner().helperFolders()
        let byPath = Dictionary(uniqueKeysWithValues: found.map { ($0.item.path, $0) })
        let filed = try #require(byPath.first { $0.key.hasSuffix(file) }?.value)
        #expect(filed.cleanupClass == .never && filed.item.note == LeftoverScanner.setAsideLinkNote)
        let opened = try #require(byPath.first { $0.key.hasSuffix(open) }?.value)
        #expect(opened.cleanupClass == .needsReview)
        #expect(!LeftoverScanner.isJudgeable(rig.paths.root.appendingPathComponent("agents/\(open)").path, sessionId: open))
    }

    @Test func aFolderWhoseSocketCannotBeNamedCountsAsInUse() {
        #expect(LeftoverScanner.isInUse("/nonexistent-octopod-folder", socket: nil))
    }

    @Test func aStoreThatCannotSayWhatWasSetAsideListsNoHelperFolder() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let (host, _) = try await setAside(rig)
        try rig.store.rawDatabase.execute("ALTER TABLE set_aside_folders RENAME TO gone")
        #expect(await host.engine.currentScanner().helperFolders().isEmpty)
    }
}
