import Foundation
import Testing
@testable import MCHost

@Suite struct OwnedCachesTests {
    @Test func ownedCachesListOnlyFoldersUnderTheAppsDataAndSkipLiveSessions() throws {
        let app = realTemporaryDirectory() + "/mc-caches-" + UUID().uuidString.prefix(8)
        defer { try? FileManager.default.removeItem(atPath: app) }
        #expect(OwnedCaches.entries(appSupport: app, liveSessionIds: []).isEmpty)
        let attachments = app + "/attachments"
        for name in ["live", "gone-1", "gone-2", ".incoming", "not a session", "worktrees"] {
            try FileManager.default.createDirectory(atPath: attachments + "/" + name, withIntermediateDirectories: true)
        }
        // Not folders: a file and a link named like sessions. And the app's other folders, never listed.
        try Data().write(to: URL(fileURLWithPath: attachments + "/file"))
        try FileManager.default.createSymbolicLink(atPath: attachments + "/link", withDestinationPath: attachments + "/live")
        for name in ["worktrees/abc/s-1", "logs", "logos", "settings", "bin", "review"] {
            try FileManager.default.createDirectory(atPath: app + "/" + name, withIntermediateDirectories: true)
        }
        let entries = OwnedCaches.entries(appSupport: app, liveSessionIds: ["live"])
        #expect(entries.allSatisfy { $0.path.hasPrefix(app + "/") && !$0.path.contains("/live") })
        #expect(entries.map(\.path) == [attachments + "/gone-1", attachments + "/gone-2", attachments + "/worktrees"])
        #expect(entries.allSatisfy { $0.olderThan == 86_400 && $0.label == "attachments of a session that was removed" })
        #expect(OwnedCaches.entries(appSupport: app, liveSessionIds: ["live", "gone-1", "gone-2", "worktrees"]).isEmpty)
    }

    @Test func oneScanListsABoundedNumber() throws {
        let app = realTemporaryDirectory() + "/mc-caches-" + UUID().uuidString.prefix(8)
        defer { try? FileManager.default.removeItem(atPath: app) }
        for index in 0..<(OwnedCaches.maxEntries + 3) {
            try FileManager.default.createDirectory(atPath: app + "/attachments/s-\(index)", withIntermediateDirectories: true)
        }
        #expect(OwnedCaches.entries(appSupport: app, liveSessionIds: []).count == OwnedCaches.maxEntries)
    }
}
