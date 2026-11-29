import Foundation
import Testing
@testable import MCHost

@Suite struct OwnedCachesTests {
    static let previews = OwnedCaches.Kind(folder: "previews", olderThan: 86_400, label: "previews of a session that was removed")

    @Test func nothingUnderTheAppsDataIsACacheToday() throws {
        let app = realTemporaryDirectory() + "/mc-caches-" + UUID().uuidString.prefix(8)
        defer { try? FileManager.default.removeItem(atPath: app) }
        // Attachments have a sweep of their own; no folder of the host is in the table.
        for name in ["attachments/gone", "worktrees/abc/s-1", "logs/gone", "logos/gone", "settings/gone", "bin/gone", "review/gone"] {
            try FileManager.default.createDirectory(atPath: app + "/" + name, withIntermediateDirectories: true)
        }
        #expect(OwnedCaches.table.isEmpty)
        #expect(OwnedCaches.entries(appSupport: app, liveSessionIds: []).isEmpty)
    }

    @Test func ownedCachesListOnlyFoldersUnderTheAppsDataAndSkipLiveSessions() throws {
        let app = realTemporaryDirectory() + "/mc-caches-" + UUID().uuidString.prefix(8)
        defer { try? FileManager.default.removeItem(atPath: app) }
        #expect(OwnedCaches.entries(appSupport: app, liveSessionIds: [], kinds: [Self.previews]).isEmpty)
        let previews = app + "/previews"
        for name in ["live", "gone-1", "gone-2", ".incoming", "not a session"] {
            try FileManager.default.createDirectory(atPath: previews + "/" + name, withIntermediateDirectories: true)
        }
        // Not folders: a file and a link named like sessions. And other folders of the app.
        try Data().write(to: URL(fileURLWithPath: previews + "/file"))
        try FileManager.default.createSymbolicLink(atPath: previews + "/link", withDestinationPath: previews + "/live")
        try FileManager.default.createDirectory(atPath: app + "/worktrees/abc/gone-1", withIntermediateDirectories: true)
        let entries = OwnedCaches.entries(appSupport: app, liveSessionIds: ["live"], kinds: [Self.previews])
        #expect(entries.allSatisfy { $0.path.hasPrefix(app + "/") && !$0.path.contains("/live") })
        #expect(entries.map(\.path) == [previews + "/gone-1", previews + "/gone-2"])
        #expect(entries.allSatisfy { $0.olderThan == 86_400 && $0.label == Self.previews.label && $0.root == previews })
        #expect(OwnedCaches.entries(appSupport: app, liveSessionIds: ["live", "gone-1", "gone-2"], kinds: [Self.previews]).isEmpty)
        // A kind whose folder is not one plain name under the app's data lists nothing.
        for folder in ["", ".", "..", "../" + (app as NSString).lastPathComponent + "/previews", "previews/gone-1", "/previews"] {
            let kind = OwnedCaches.Kind(folder: folder, olderThan: 0, label: "")
            #expect(OwnedCaches.entries(appSupport: app, liveSessionIds: [], kinds: [kind]).isEmpty, "\(folder)")
        }
    }

    @Test func oneScanListsABoundedNumberPerKind() throws {
        let app = realTemporaryDirectory() + "/mc-caches-" + UUID().uuidString.prefix(8)
        defer { try? FileManager.default.removeItem(atPath: app) }
        for index in 0..<(OwnedCaches.maxEntries + 3) {
            try FileManager.default.createDirectory(atPath: app + "/previews/s-\(index)", withIntermediateDirectories: true)
        }
        #expect(OwnedCaches.entries(appSupport: app, liveSessionIds: [], kinds: [Self.previews]).count == OwnedCaches.maxEntries)
    }
}
