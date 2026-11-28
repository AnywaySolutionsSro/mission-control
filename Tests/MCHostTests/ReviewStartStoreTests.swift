import Foundation
import Testing
@testable import MCHost

@Suite struct ReviewStartStoreTests {
    static let commit = String(repeating: "ab", count: 20)

    func withStore(_ body: (ReviewStartStore, URL) throws -> Void) throws {
        let base = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-start-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try body(ReviewStartStore(directory: base.appendingPathComponent("review")), base)
    }

    @Test func recordsReadsAndRemoves() throws {
        try withStore { store, _ in
            #expect(store.commit(for: "s-1") == nil)
            #expect(store.record(Self.commit, for: "s-1"))
            #expect(store.commit(for: "s-1") == Self.commit)
            var info = stat()
            #expect(lstat(store.directory.path, &info) == 0)
            #expect(info.st_mode & 0o777 == 0o700)
            store.remove("s-1")
            #expect(store.commit(for: "s-1") == nil)
            store.remove("../escape")
        }
    }

    @Test func refusesBadIdsAndCommits() throws {
        try withStore { store, base in
            #expect(!store.record("not-hex", for: "s-1"))
            #expect(!store.record(Self.commit, for: "../x"))
            #expect(!store.record(Self.commit, for: ""))
            #expect(!store.record(Self.commit, for: String(repeating: "a", count: 129)))
            #expect(store.commit(for: "a/b") == nil)
            // A directory that is not ours (here, a file in the way) is refused.
            let blocked = ReviewStartStore(directory: base.appendingPathComponent("file"))
            try Data("x".utf8).write(to: blocked.directory)
            #expect(!blocked.record(Self.commit, for: "s-1"))
        }
    }

    @Test func ignoresCorruptRecords() throws {
        try withStore { store, _ in
            #expect(store.record(Self.commit, for: "s-1"))
            try Data("zz".utf8).write(to: try #require(store.url(for: "s-1")))
            #expect(store.commit(for: "s-1") == nil)
            try Data(repeating: 0x61, count: 65).write(to: try #require(store.url(for: "s-1")))
            #expect(store.commit(for: "s-1") == nil)
        }
    }

    @Test func commitIds() {
        #expect(ReviewStartStore.isCommitId(String(repeating: "0", count: 40)))
        #expect(ReviewStartStore.isCommitId(String(repeating: "f", count: 64)))
        #expect(!ReviewStartStore.isCommitId(String(repeating: "F", count: 40)))
        #expect(!ReviewStartStore.isCommitId(String(repeating: "0", count: 41)))
        #expect(!ReviewStartStore.isCommitId(String(repeating: "g", count: 40)))
    }
}
