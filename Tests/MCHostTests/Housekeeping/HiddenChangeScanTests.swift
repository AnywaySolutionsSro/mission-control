import Foundation
import MCProtocol
import Testing
@testable import MCHost

@Suite struct HiddenChangeScanTests {
    static let cat = URL(fileURLWithPath: "/bin/cat")

    /// A file holding `listing`, in a folder of its own.
    func file(_ listing: Data) throws -> URL {
        let folder = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-list-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("listing")
        try listing.write(to: file)
        return file
    }

    func listing(_ records: [String]) -> Data {
        Data(records.flatMap { Array($0.utf8) + [0] })
    }

    @Test func onlyTheFirstByteOfEachRecordIsLookedAt() {
        func hides(_ records: [String], chunk size: Int = 1_000) -> Bool {
            var walk = HiddenChangeScan.Records()
            let data = listing(records)
            return stride(from: 0, to: data.count, by: size).contains { walk.hides(data.subdata(in: $0..<min($0 + size, data.count))) }
        }
        #expect(!hides([]) && !hides(["H README.md"]) && !hides(["H a", "M b", "R c", "C d", "K e"]))
        // A path may hold anything, a lower-case letter or an S or a newline: it is not a tag.
        #expect(!hides(["H Sources/s.swift", "H notes\nh not a record", "H S"]))
        // Assume-unchanged (a lower-case tag), skip-worktree (S, or s with both), and anything that is not a tag.
        for records in [["h a"], ["H a", "S b"], ["H a", "s b"], ["H a", "? b"], ["H a", ""], [" a"], ["1 a"], ["é a"]] {
            #expect(hides(records), "\(records)")
        }
        // The same answers however the stream is cut into chunks.
        for size in 1...7 {
            #expect(!hides(["H alpha", "H beta", "M gamma"], chunk: size), "\(size)")
            #expect(hides(["H alpha", "H beta", "h gamma"], chunk: size), "\(size)")
            #expect(hides(["H alpha", "S beta", "H gamma"], chunk: size), "\(size)")
        }
    }

    @Test func cleanOnlyWhenTheListingEndsWithoutAHitAndGitSucceeded() async throws {
        let clean = try file(listing(["H a", "H b"]))
        let flagged = try file(listing(["H a", "h b", "H c"]))
        defer { for url in [clean, flagged] { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) } }
        let scan = HiddenChangeScan()
        #expect(await scan.showsNone(Self.cat, [clean.path]))
        #expect(await HiddenChangeScan(chunkBytes: 1).showsNone(Self.cat, [clean.path]))
        #expect(await scan.showsNone(Self.cat, ["/dev/null"]))
        #expect(await !scan.showsNone(Self.cat, [flagged.path]))
        // The listing was fine, but the command failed: not clean.
        #expect(await !scan.showsNone(Self.cat, [clean.path, clean.path + "-missing"]))
        #expect(await !scan.showsNone(URL(fileURLWithPath: "/usr/bin/false"), []))
        // A command that cannot be started.
        #expect(await !scan.showsNone(clean.appendingPathExtension("missing"), []))
        // More output than is read.
        #expect(await !HiddenChangeScan(maxBytes: 7).showsNone(Self.cat, [clean.path]))
        #expect(await HiddenChangeScan(maxBytes: 8).showsNone(Self.cat, [clean.path]))
    }

    @Test func aGitThatDoesNotAnswerInTimeIsKilledAndReadsAsNotClean() async {
        let started = Date()
        #expect(await !HiddenChangeScan(timeout: 0.2).showsNone(URL(fileURLWithPath: "/bin/sleep"), ["30"]))
        // (Killed at the deadline, not waited out.)
        #expect(Date().timeIntervalSince(started) < 15)
    }

    @Test func aRepositoryOfThirtyThousandFilesIsCheckedInFull() async throws {
        let f = try LeftoverFixture()
        defer { f.cleanup() }
        // Names long enough that the whole listing is well over the 1 MiB a buffered read would take.
        try FileManager.default.createDirectory(atPath: f.repo + "/bulk", withIntermediateDirectories: true)
        let names = (0..<30_000).map { String(format: "bulk/a-generated-file-with-a-long-name-%06d.txt", $0) }
        for name in names { FileManager.default.createFile(atPath: f.repo + "/" + name, contents: nil) }
        try f.fixture.git(["add", "-A"])
        try f.fixture.git(["commit", "-q", "-m", "Thirty thousand files"])
        #expect(try f.fixture.git(["ls-files", "-v", "-z"]).utf8.count > 1 << 20)
        let tree = try f.addWorktree("big")
        func classOf(_ path: String) async -> String? {
            await f.scanner().scan(projects: [f.repo]).found.first { $0.item.path == path }?.item.cleanupClass
        }
        #expect(await classOf(tree) == "needsReview")
        // One flagged file near the end of the listing, with an edit no status shows.
        let last = try #require(names.dropLast(3).last)
        try f.fixture.git(["update-index", "--assume-unchanged", last], in: tree)
        try f.fixture.write(last, "edited", in: tree)
        #expect(try f.fixture.git(["-c", "status.showUntrackedFiles=all", "status", "--porcelain"], in: tree).isEmpty)
        #expect(await classOf(tree) == "never")
    }
}
