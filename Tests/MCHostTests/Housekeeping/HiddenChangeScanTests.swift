import Darwin
import Foundation
import MCProtocol
import Synchronization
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

    @Test func aReadThatFailsIsNotTheEndOfACleanListing() async throws {
        let clean = try file(listing(["H a", "H b"]))
        defer { try? FileManager.default.removeItem(at: clean.deletingLastPathComponent()) }
        struct Broken: Error {}
        #expect(await !HiddenChangeScan(read: { _, _ in throw Broken() }).showsNone(Self.cat, [clean.path]))
        // A read that answers nothing at all is the end, as an empty one is.
        #expect(await HiddenChangeScan(read: { _, _ in nil }).showsNone(Self.cat, ["/dev/null"]))
    }

    /// What the process holds in memory right now, in bytes.
    static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return Int(info.phys_footprint)
    }

    @Test func aLargeListingIsReadWithoutBeingKept() async throws {
        // 200 MiB of records, read to the end. Kept chunks would add all of it to the
        // process; released ones add one chunk. Each chunk also reports how many are alive.
        let record = Data("H a-file-with-a-name-of-some-length.txt".utf8) + [0]
        let block = Data((0..<((1 << 20) / record.count)).flatMap { _ in record })
        let big = try file(Data())
        defer { try? FileManager.default.removeItem(at: big.deletingLastPathComponent()) }
        let handle = try FileHandle(forWritingTo: big)
        for _ in 0..<200 { try handle.write(contentsOf: block) }
        try handle.close()

        let live = Mutex<(now: Int, most: Int, read: Int)>((0, 0, 0))
        let scan = HiddenChangeScan(read: { handle, count in
            guard let chunk = try handle.read(upToCount: count), !chunk.isEmpty else { return nil }
            live.withLock { $0 = ($0.now + 1, max($0.most, $0.now + 1), $0.read + chunk.count) }
            // (A copy whose storage says when it is freed.)
            let bytes = UnsafeMutableRawPointer.allocate(byteCount: chunk.count, alignment: 1)
            chunk.copyBytes(to: bytes.assumingMemoryBound(to: UInt8.self), count: chunk.count)
            return Data(bytesNoCopy: bytes, count: chunk.count, deallocator: .custom { pointer, _ in
                pointer.deallocate()
                live.withLock { $0.now -= 1 }
            })
        })
        let before = Self.footprint()
        let peak = Mutex(before)
        let sampler = Task {
            while !Task.isCancelled {
                peak.withLock { $0 = max($0, Self.footprint()) }
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        #expect(await scan.showsNone(Self.cat, [big.path]))
        sampler.cancel()
        #expect(live.withLock { $0.read } >= 199 << 20)
        // One chunk alive at a time, and none left.
        #expect(live.withLock { $0.most } == 1 && live.withLock { $0.now } == 0)
        // The process grew by far less than the listing (other tests run beside this one: the bound is loose).
        #expect(peak.withLock { $0 } - before < 120 << 20)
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
