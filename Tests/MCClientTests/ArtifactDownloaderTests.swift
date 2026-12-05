import CryptoKit
import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCClient

/// Plays the host for an `ArtifactDownloader`: each sent message goes to `respond`, whose
/// replies are fed back to the downloader. Returning nil drops the request (no answer).
final class FakeArtifactHost: Sendable {
    struct NotConnected: Error {}

    private let state = Mutex<(sent: [ClientMessage], downloader: ArtifactDownloader?, failSends: Int)>(([], nil, 0))
    let respond: @Sendable (ClientMessage, Int) -> [ServerMessage]?

    init(respond: @escaping @Sendable (ClientMessage, Int) -> [ServerMessage]?) {
        self.respond = respond
    }

    var sent: [ClientMessage] { state.withLock { $0.sent } }

    func failNextSends(_ count: Int) {
        state.withLock { $0.failSends = count }
    }

    func attach(_ downloader: ArtifactDownloader) {
        state.withLock { $0.downloader = downloader }
    }

    func send(_ message: ClientMessage) async throws {
        let (index, downloader, fail) = state.withLock { state -> (Int, ArtifactDownloader?, Bool) in
            state.sent.append(message)
            let fail = state.failSends > 0
            if fail { state.failSends -= 1 }
            return (state.sent.count - 1, state.downloader, fail)
        }
        if fail { throw NotConnected() }
        guard let replies = respond(message, index), let downloader else { return }
        Task {
            for reply in replies {
                await downloader.receive(reply)
            }
        }
    }
}

/// Serves a file's bytes the way the host does.
func serveFile(_ bytes: Data, _ message: ClientMessage) -> [ServerMessage]? {
    guard case .readArtifactChunk(_, let id, let offset, let length) = message else { return nil }
    let start = Int(offset)
    let end = min(bytes.count, start + length)
    return [.artifactChunk(id: id, offset: offset, data: bytes.subdata(in: start..<end), eof: end == bytes.count)]
}

/// Serves a prepared zip.
func serveZip(_ zip: Data, prepared: PreparedDownload, _ message: ClientMessage) -> [ServerMessage]? {
    switch message {
    case .prepareArtifactDownload:
        return [.artifactPrepared(prepared)]
    case .readDownloadChunk(let downloadId, let offset, let length):
        let start = Int(offset)
        let end = min(zip.count, start + length)
        return [.artifactChunk(id: downloadId.uuidString, offset: offset, data: zip.subdata(in: start..<end), eof: end == zip.count)]
    default:
        return []
    }
}

func sha(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// An extractor that lists and unpacks what it is told to.
struct ScriptedExtractor: ArchiveExtracting {
    let listed: [String]
    let unpacks: Bool

    func entries(of zip: URL) async throws -> [String] { listed }

    func extract(_ zip: URL, into directory: URL) async throws {
        guard unpacks else { return }
        try FileManager.default.createDirectory(at: directory.appendingPathComponent(listed[0]), withIntermediateDirectories: true)
    }
}

@Suite struct ArtifactDownloaderTests {
    struct Box {
        let base: URL
        var root: URL { base.appendingPathComponent("Downloads") }

        init() throws {
            base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mc-dl-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        }

        func remove() { try? FileManager.default.removeItem(at: base) }

        func downloader(
            _ host: FakeArtifactHost, extractor: any ArchiveExtracting = DittoExtractor(), retries: Int = 5,
            replyTimeout: Duration = .seconds(10)
        ) -> ArtifactDownloader {
            // A clock that stands still: every chunk counts as fast, so the sizes asked for
            // double predictably (16, 32, 64, 128, 256, then 512 KiB).
            let start = ContinuousClock.now
            let timing = ArtifactDownloader.Timing(
                replyTimeout: replyTimeout, prepareTimeout: replyTimeout, retryDelay: .milliseconds(1), maxRetries: retries,
                now: { start })
            let downloader = ArtifactDownloader(root: root, timing: timing, extractor: extractor, send: host.send)
            host.attach(downloader)
            return downloader
        }
    }

    static func file(_ path: String, size: Int, project: String = "/Users/me/code/My App") -> ArtifactInfo {
        ArtifactInfo(
            projectPath: project, relativePath: path, kind: ArtifactKind.classify(path, isDirectory: false), sizeBytes: Int64(size),
            modifiedAt: Date(), isDirectory: false, origin: .changedInGit)
    }

    static func bundle(_ path: String) -> ArtifactInfo {
        ArtifactInfo(
            projectPath: "/p/app", relativePath: path, kind: .appBundle, sizeBytes: 10, modifiedAt: Date(), isDirectory: true,
            origin: .buildOutput)
    }

    static let bytes = Data((0..<(ArtifactLimits.maxChunkBytes * 2 + 100)).map { UInt8(truncatingIfNeeded: $0) })

    final class Progress: Sendable {
        let values = Mutex<[ArtifactProgress]>([])
        func record(_ value: ArtifactProgress) { values.withLock { $0.append(value) } }
    }

    // MARK: Files

    @Test func downloadsAFileInChunksWithProgress() async throws {
        let box = try Box()
        defer { box.remove() }
        let host = FakeArtifactHost { message, _ in serveFile(Self.bytes, message) }
        let artifact = Self.file("dist/out/report.bin", size: Self.bytes.count)
        let progress = Progress()
        let url = try await box.downloader(host).download(artifact, sessionId: "s") { progress.record($0) }
        #expect(url == box.root.appendingPathComponent("My App/dist/out/report.bin"))
        #expect(try Data(contentsOf: url) == Self.bytes)
        let lengths = host.sent.compactMap { message -> Int? in
            guard case .readArtifactChunk(_, _, _, let length) = message else { return nil }
            return length
        }
        #expect(lengths == [16, 32, 64, 128, 256, 512, 512].map { $0 * 1024 })
        #expect(progress.values.withLock { $0.last }?.fraction == 1)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        #expect(leftovers == ["report.bin"])
    }

    /// With the default timing chunks are timed on the real clock: whatever sizes that
    /// gives, the file arrives whole and no chunk is asked for above the protocol's limit.
    @Test func onTheRealClockTheFileStillArrivesWholeInChunksWithinTheLimit() async throws {
        let box = try Box()
        defer { box.remove() }
        let host = FakeArtifactHost { message, _ in serveFile(Self.bytes, message) }
        let downloader = ArtifactDownloader(root: box.root, extractor: DittoExtractor(), send: host.send)
        host.attach(downloader)
        let url = try await downloader.download(Self.file("real.bin", size: Self.bytes.count), sessionId: "s")
        #expect(try Data(contentsOf: url) == Self.bytes)
        let lengths = host.sent.compactMap { message -> Int? in
            guard case .readArtifactChunk(_, _, _, let length) = message else { return nil }
            return length
        }
        #expect(lengths.first == 16 * 1024)
        #expect(lengths.allSatisfy { (16 * 1024...ArtifactLimits.maxChunkBytes).contains($0) })
    }

    @Test func neverOverwritesAnExistingFile() async throws {
        let box = try Box()
        defer { box.remove() }
        let folder = box.root.appendingPathComponent("My App")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: folder.appendingPathComponent("notes.txt"))
        try Data("mine too".utf8).write(to: folder.appendingPathComponent("notes 2.txt"))
        let host = FakeArtifactHost { message, _ in serveFile(Data("new".utf8), message) }
        let url = try await box.downloader(host).download(Self.file("notes.txt", size: 3), sessionId: "s")
        #expect(url.lastPathComponent == "notes 3.txt")
        #expect(try String(contentsOf: folder.appendingPathComponent("notes.txt"), encoding: .utf8) == "mine")
        #expect(try String(contentsOf: url, encoding: .utf8) == "new")
    }

    @Test func resumesFromTheLastOffsetAfterTimeoutsAndDisconnects() async throws {
        let box = try Box()
        defer { box.remove() }
        // The second request goes unanswered; the third send fails (not connected).
        let host = FakeArtifactHost { message, index in index == 1 ? nil : serveFile(Self.bytes, message) }
        let downloader = box.downloader(host, replyTimeout: .milliseconds(100))
        let task = Task { try await downloader.download(Self.file("big.bin", size: Self.bytes.count), sessionId: "s") }
        while host.sent.count < 2 { await Task.yield() }
        host.failNextSends(1)
        let url = try await task.value
        #expect(try Data(contentsOf: url) == Self.bytes)
        let offsets = host.sent.compactMap { message -> Int64? in
            guard case .readArtifactChunk(_, _, let offset, _) = message else { return nil }
            return offset
        }
        // The second chunk (at 16 KiB) is asked for three times, then the rest follows.
        #expect(offsets == [0, 16, 16, 16, 48, 112, 240, 496, 1_008].map { Int64($0 * 1024) })
    }

    @Test func aStaleChunkForAnotherOffsetIsIgnored() async throws {
        let box = try Box()
        defer { box.remove() }
        let host = FakeArtifactHost { message, _ in
            guard case .readArtifactChunk(_, let id, _, _) = message else { return nil }
            return [.artifactChunk(id: id, offset: 99, data: Data("bad".utf8), eof: true), .error("noise")]
                + serveFile(Data("good".utf8), message)!
        }
        let url = try await box.downloader(host).download(Self.file("a.txt", size: 4), sessionId: "s")
        #expect(try String(contentsOf: url, encoding: .utf8) == "good")
    }

    @Test func hostRefusalsFailAndTransientOnesAreRetried() async throws {
        let box = try Box()
        defer { box.remove() }
        let refusing = FakeArtifactHost { message, _ in
            guard case .readArtifactChunk(_, let id, _, _) = message else { return nil }
            return [.artifactError(id: id, code: .refused, message: "no")]
        }
        await #expect(throws: ArtifactTransferError.host(.refused, "no")) {
            try await box.downloader(refusing).download(Self.file("a.txt", size: 1), sessionId: "s")
        }
        let limited = FakeArtifactHost { message, index in
            guard index == 0, case .readArtifactChunk(_, let id, _, _) = message else { return serveFile(Data("ok".utf8), message) }
            return [.artifactError(id: id, code: .rateLimited, message: "slow")]
        }
        let url = try await box.downloader(limited).download(Self.file("b.txt", size: 2), sessionId: "s")
        #expect(try String(contentsOf: url, encoding: .utf8) == "ok")
        let always = FakeArtifactHost { message, _ in
            guard case .readArtifactChunk(_, let id, _, _) = message else { return nil }
            return [.artifactError(id: id, code: .busy, message: "busy")]
        }
        await #expect(throws: ArtifactTransferError.tooManyRetries) {
            try await box.downloader(always, retries: 2).download(Self.file("c.txt", size: 1), sessionId: "s")
        }
    }

    @Test func repliesThatDoNotFitAreProtocolViolations() async throws {
        let box = try Box()
        defer { box.remove() }
        let replies: [@Sendable (String) -> ServerMessage] = [
            { .artifactChunk(id: $0, offset: 0, data: Data(), eof: false) },
            { .artifactChunk(id: $0, offset: 0, data: Data(count: ArtifactLimits.maxChunkBytes + 1), eof: true) },
            { .artifactPrepared(PreparedDownload(artifactId: $0, downloadId: UUID(), sizeBytes: 1, sha256: "")) },
        ]
        for reply in replies {
            let host = FakeArtifactHost { message, _ in
                guard case .readArtifactChunk(_, let id, _, _) = message else { return nil }
                return [reply(id)]
            }
            await #expect(throws: ArtifactTransferError.protocolViolation) {
                try await box.downloader(host).download(Self.file("x.txt", size: 1), sessionId: "s")
            }
        }
    }

    @Test func cancellingStopsAndRemovesThePartialFile() async throws {
        let box = try Box()
        defer { box.remove() }
        let host = FakeArtifactHost { _, _ in nil }
        let downloader = box.downloader(host)
        let task = Task { try await downloader.download(Self.file("slow.txt", size: 9), sessionId: "s") }
        while host.sent.isEmpty { await Task.yield() }
        // The same artifact cannot be downloaded twice at once.
        await #expect(throws: ArtifactTransferError.alreadyDownloading) {
            try await downloader.download(Self.file("slow.txt", size: 9), sessionId: "s")
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        let folder = box.root.appendingPathComponent("My App")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func aDestinationThatCannotBeCreatedFails() async throws {
        let box = try Box()
        defer { box.remove() }
        try Data().write(to: box.root)
        let host = FakeArtifactHost { message, _ in serveFile(Data("x".utf8), message) }
        await #expect(throws: (any Error).self) {
            try await box.downloader(host).download(Self.file("a.txt", size: 1), sessionId: "s")
        }
    }

    // MARK: Bundles

    /// A real zip of `App.app` made by ditto, as the host makes it.
    static func appZip(in box: Box) async throws -> Data {
        let app = box.base.appendingPathComponent("src/App.app/Contents")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try Data("plist".utf8).write(to: app.appendingPathComponent("Info.plist"))
        let zip = box.base.appendingPathComponent("app.zip")
        _ = try await DittoExtractor.run(
            DittoExtractor.ditto, ["-c", "-k", "--sequesterRsrc", "--keepParent", app.deletingLastPathComponent().path, zip.path])
        return try Data(contentsOf: zip)
    }

    @Test func downloadsVerifiesAndUnpacksABundle() async throws {
        let box = try Box()
        defer { box.remove() }
        let zip = try await Self.appZip(in: box)
        let artifact = Self.bundle("build/App.app")
        let prepared = PreparedDownload(artifactId: artifact.id, downloadId: UUID(), sizeBytes: Int64(zip.count), sha256: sha(zip))
        let host = FakeArtifactHost { message, _ in serveZip(zip, prepared: prepared, message) }
        let url = try await box.downloader(host).download(artifact, sessionId: "s")
        #expect(url.path == box.root.appendingPathComponent("app/build/App.app").path)
        #expect(try String(contentsOf: url.appendingPathComponent("Contents/Info.plist"), encoding: .utf8) == "plist")
        #expect(host.sent.contains(.releaseArtifactDownload(downloadId: prepared.downloadId)))
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path) == ["App.app"])
        // Again: a second copy, never over the first.
        let second = try await box.downloader(host).download(artifact, sessionId: "s")
        #expect(second.lastPathComponent == "App 2.app")
    }

    @Test func aBundleWithTheWrongChecksumIsRefused() async throws {
        let box = try Box()
        defer { box.remove() }
        let zip = try await Self.appZip(in: box)
        let artifact = Self.bundle("App.app")
        let prepared = PreparedDownload(artifactId: artifact.id, downloadId: UUID(), sizeBytes: Int64(zip.count), sha256: "00")
        let host = FakeArtifactHost { message, _ in serveZip(zip, prepared: prepared, message) }
        await #expect(throws: ArtifactTransferError.checksumMismatch) {
            try await box.downloader(host).download(artifact, sessionId: "s")
        }
    }

    @Test func aDroppedPreparedDownloadIsPreparedAgainAndResumed() async throws {
        let box = try Box()
        defer { box.remove() }
        let zip = Data((0..<(ArtifactLimits.maxChunkBytes + 10)).map { UInt8(truncatingIfNeeded: $0 * 7) })
        let artifact = Self.bundle("App.app")
        let same = PreparedDownload(artifactId: artifact.id, downloadId: UUID(), sizeBytes: Int64(zip.count), sha256: sha(zip))
        let again = PreparedDownload(artifactId: artifact.id, downloadId: UUID(), sizeBytes: Int64(zip.count), sha256: sha(zip))
        let prepares = Mutex(0)
        let host = FakeArtifactHost { message, _ in
            switch message {
            case .prepareArtifactDownload:
                let count = prepares.withLock { $0 += 1; return $0 }
                return [.artifactPrepared(count == 1 ? same : again)]
            case .readDownloadChunk(let id, let offset, _) where id == same.downloadId && offset > 0:
                return [.artifactError(id: id.uuidString, code: .unknownDownload, message: "gone")]
            default:
                return serveZip(zip, prepared: again, message)
            }
        }
        let extractor = ScriptedExtractor(listed: ["App.app/", "__MACOSX/._App.app"], unpacks: true)
        let url = try await box.downloader(host, extractor: extractor).download(artifact, sessionId: "s")
        #expect(url.lastPathComponent == "App.app")
        let reads = host.sent.compactMap { message -> Int64? in
            guard case .readDownloadChunk(_, let offset, _) = message else { return nil }
            return offset
        }
        // Kept the first chunk: the repacked zip is the same.
        #expect(reads == [0, 16, 16, 32, 64, 128, 256, 512].map { Int64($0 * 1024) })
    }

    @Test func aChangedBundleRestartsFromZeroAndEndlessDropsGiveUp() async throws {
        let box = try Box()
        defer { box.remove() }
        let zip = Data((0..<(ArtifactLimits.maxChunkBytes + 10)).map { UInt8(truncatingIfNeeded: $0) })
        let artifact = Self.bundle("App.app")
        let first = PreparedDownload(artifactId: artifact.id, downloadId: UUID(), sizeBytes: Int64(zip.count), sha256: "old")
        let fresh = PreparedDownload(artifactId: artifact.id, downloadId: UUID(), sizeBytes: Int64(zip.count), sha256: sha(zip))
        let prepares = Mutex(0)
        let host = FakeArtifactHost { message, _ in
            switch message {
            case .prepareArtifactDownload:
                let count = prepares.withLock { $0 += 1; return $0 }
                return [.artifactPrepared(count == 1 ? first : fresh)]
            case .readDownloadChunk(let id, let offset, _) where id == first.downloadId && offset > 0:
                return [.artifactError(id: id.uuidString, code: .unknownDownload, message: "gone")]
            default:
                return serveZip(zip, prepared: fresh, message)
            }
        }
        let extractor = ScriptedExtractor(listed: ["App.app/"], unpacks: true)
        _ = try await box.downloader(host, extractor: extractor).download(artifact, sessionId: "s")
        let reads = host.sent.compactMap { message -> Int64? in
            guard case .readDownloadChunk(_, let offset, _) = message else { return nil }
            return offset
        }
        #expect(reads == [0, 16, 0, 16, 48, 112, 240, 496].map { Int64($0 * 1024) })

        let dropping = FakeArtifactHost { message, _ in
            if case .readDownloadChunk(let id, _, _) = message {
                return [.artifactError(id: id.uuidString, code: .unknownDownload, message: "gone")]
            }
            return serveZip(zip, prepared: fresh, message)
        }
        await #expect(throws: ArtifactTransferError.tooManyRetries) {
            try await box.downloader(dropping, extractor: extractor, retries: 2).download(artifact, sessionId: "s")
        }
    }

    @Test func unsafeOrEmptyArchivesAreRefused() async throws {
        let box = try Box()
        defer { box.remove() }
        let zip = Data("zip".utf8)
        let artifact = Self.bundle("App.app")
        let prepared = PreparedDownload(artifactId: artifact.id, downloadId: UUID(), sizeBytes: 3, sha256: sha(zip))
        let host = FakeArtifactHost { message, _ in serveZip(zip, prepared: prepared, message) }
        for extractor in [
            ScriptedExtractor(listed: ["App.app/", "App.app/../../evil"], unpacks: false),
            ScriptedExtractor(listed: ["/etc/evil"], unpacks: false),
            ScriptedExtractor(listed: ["Other.app/"], unpacks: false),
            ScriptedExtractor(listed: [], unpacks: false),
            ScriptedExtractor(listed: ["App.app/"], unpacks: false),
        ] {
            await #expect(throws: ArtifactTransferError.unsafeArchive) {
                try await box.downloader(host, extractor: extractor).download(artifact, sessionId: "s")
            }
        }
    }

    @Test func prepareFailuresAreReported() async throws {
        let box = try Box()
        defer { box.remove() }
        let artifact = Self.bundle("App.app")
        let cases: [(ServerMessage, ArtifactTransferError)] = [
            (.artifactError(id: artifact.id, code: .refused, message: "no"), .host(.refused, "no")),
            (.artifactPrepared(PreparedDownload(
                artifactId: artifact.id, downloadId: UUID(), sizeBytes: ArtifactLimits.maxDownloadBytes + 1, sha256: "")),
             .protocolViolation),
        ]
        for (reply, expected) in cases {
            let host = FakeArtifactHost { message, _ in
                guard case .prepareArtifactDownload = message else { return nil }
                return [reply]
            }
            await #expect(throws: expected) {
                try await box.downloader(host).download(artifact, sessionId: "s")
            }
        }
    }

    // MARK: Helpers

    @Test func namesAreMadeSafe() {
        #expect(ArtifactDownloader.safeName("../x") == "_._x")
        #expect(ArtifactDownloader.safeName("a/b:c\u{1}") == "a_b_c_")
        #expect(ArtifactDownloader.safeName("") == "_")
        #expect(ArtifactDownloader.safeName(".hidden") == "_hidden")
        #expect(ArtifactDownloader.safeName(String(repeating: "é", count: 300)).utf8.count <= ArtifactDownloader.maxNameBytes)
        #expect(ArtifactDownloader.candidates(for: "a.tar")[1] == "a 2.tar")
        #expect(ArtifactDownloader.candidates(for: "Makefile")[1] == "Makefile 2")
        #expect(ArtifactDownloader.candidates(for: "x").count == ArtifactDownloader.maxSuffix)
        #expect(ArtifactDownloader.isSafeEntry("App.app/Contents/x", bundle: "App.app"))
        #expect(!ArtifactDownloader.isSafeEntry("App.app/../x", bundle: "App.app"))
        #expect(ArtifactDownloader.isSafeArchive(["App.app/", "App.app/Contents/", "App.app/Contents/x"], bundle: "App.app"))
        // A symlink entry with an entry beneath it would write through the link.
        #expect(!ArtifactDownloader.isSafeArchive(["App.app/link", "App.app/link/evil"], bundle: "App.app"))
        #expect(!ArtifactDownloader.isSafeArchive([], bundle: "App.app"))
        #expect(ArtifactProgress(received: 5, total: 0).fraction == 1)
        #expect(ArtifactProgress(received: 5, total: 10).fraction == 0.5)
        #expect(ArtifactDownloader.defaultRoot(home: URL(fileURLWithPath: "/Users/tester")).path == "/Users/tester/Downloads/Octopod")
        #expect(DittoExtractor.extractArguments(zip: "/z.zip", directory: "/d") == ["-x", "-k", "/z.zip", "/d"])
    }

    @Test func placingFailsWhenEveryNameIsTakenOrTheSourceIsMissing() throws {
        let box = try Box()
        defer { box.remove() }
        for name in ArtifactDownloader.candidates(for: "f") {
            FileManager.default.createFile(atPath: box.base.appendingPathComponent(name).path, contents: nil)
        }
        let source = box.base.appendingPathComponent("source")
        FileManager.default.createFile(atPath: source.path, contents: nil)
        #expect(throws: CocoaError.self) { try ArtifactDownloader.place(source, named: "f", in: box.base) }
        #expect(throws: CocoaError.self) {
            try ArtifactDownloader.place(box.base.appendingPathComponent("missing"), named: "g", in: box.base)
        }
        #expect(throws: CocoaError.self) {
            try ArtifactDownloader.createEmpty(box.base.appendingPathComponent("no/such/dir/file"))
        }
    }

    @Test func dittoExtractorListsUnpacksAndReportsFailures() async throws {
        let box = try Box()
        defer { box.remove() }
        let zipData = try await Self.appZip(in: box)
        let zip = box.base.appendingPathComponent("copy.zip")
        try zipData.write(to: zip)
        let entries = try await DittoExtractor().entries(of: zip)
        #expect(entries.contains("App.app/Contents/Info.plist"))
        let out = box.base.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try await DittoExtractor().extract(zip, into: out)
        #expect(FileManager.default.fileExists(atPath: out.appendingPathComponent("App.app/Contents/Info.plist").path))
        await #expect(throws: ArchiveError.toolFailed("zipinfo")) {
            try await DittoExtractor().entries(of: box.base.appendingPathComponent("missing.zip"))
        }
    }
}
