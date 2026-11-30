import Foundation
import MCCore
import MCProtocol
import MCSocket
import Synchronization
import Testing
@testable import MCHost

/// Answers git and ditto from closures and records every call (argv only, never a shell).
final class ArtifactRunner: ProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [(URL, [String])] = []
    private let respond: @Sendable (URL, [String]) throws -> ProcessResult

    init(respond: @escaping @Sendable (URL, [String]) throws -> ProcessResult) {
        self.respond = respond
    }

    var calls: [(URL, [String])] { lock.withLock { recorded } }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        // What `HardenedGit` asks first is answered here and not recorded.
        if executable == GitHardening.sandbox, let answer = GitPreflight.answer(args) { return answer }
        lock.withLock { recorded.append((executable, args)) }
        return try respond(executable, args)
    }

    static func ok(_ stdout: Data = Data()) -> ProcessResult {
        ProcessResult(status: 0, stdout: stdout, stderr: Data())
    }

    /// git lists `paths`; ditto writes `zipBytes` to the zip it is asked for.
    static func standard(paths: [String] = [], zipBytes: Data? = Data("PK-zip".utf8)) -> ArtifactRunner {
        ArtifactRunner { executable, args in
            if executable == GitHardening.sandbox, args.contains("ls-files") {
                return ok(Data(paths.joined(separator: "\0").utf8))
            }
            if let zipBytes, let zip = args.last {
                try zipBytes.write(to: URL(fileURLWithPath: zip))
            }
            return ok()
        }
    }
}

@Suite(.realProcesses) struct ArtifactServiceTests {
    struct Box {
        let base: URL
        let clock = TestDate()
        var project: String { base.appendingPathComponent("project").path }
        var temp: URL { base.appendingPathComponent("tmp") }
        var home: String { base.appendingPathComponent("home").path }

        init() throws {
            base = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-art-\(UUID().uuidString.prefix(8))")
            for dir in ["project/src", "project/build/Debug/App.app/Contents", "project/dist/deep/a/b", "project/.hidden", "home"] {
                try FileManager.default.createDirectory(at: base.appendingPathComponent(dir), withIntermediateDirectories: true)
            }
            try write("src/new.txt", String(repeating: "x", count: 1_000))
            try write("src/edited.md", "# hi")
            try write(".env", "SECRET=1")
            try write("build/Debug/App.app/Contents/Info.plist", "plist")
            try write("build/report.pdf", "%PDF")
            try write("dist/deep/a/b/too-deep.zip", "z")
            try write("dist/site.zip", "z")
            try write("Tool.dmg", "dmg")
            try write("notes.txt", "n")
        }

        func write(_ relative: String, _ text: String) throws {
            try Data(text.utf8).write(to: base.appendingPathComponent("project").appendingPathComponent(relative))
        }

        func service(_ runner: ArtifactRunner, maxBytes: Int64 = ArtifactLimits.maxDownloadBytes, burst: Double = 32) -> ArtifactService {
            let clock = clock
            var config = ArtifactService.Configuration(
                gitRunner: runner, git: .fake, packRunner: runner, tempRoot: temp, home: home, clock: { clock.now })
            config.maxBytes = maxBytes
            config.burst = burst
            config.readsPerSecond = 1
            config.maxPreparedPerClient = 2
            config.maxPins = 2
            return ArtifactService(config)
        }

        func remove() { try? FileManager.default.removeItem(at: base) }
    }

    static let client = UUID()

    static func items(_ replies: [ServerMessage]) -> [ArtifactInfo] {
        guard case .artifacts(_, let items)? = replies.first else { return [] }
        return items
    }

    static func error(_ replies: [ServerMessage]) -> ArtifactErrorCode? {
        guard case .artifactError(_, let code, _)? = replies.first else { return nil }
        return code
    }

    // MARK: Listing

    @Test func listsGitChangesBuildOutputsAndPinsWithoutSecrets() async throws {
        let box = try Box()
        defer { box.remove() }
        let runner = ArtifactRunner.standard(paths: ["src/new.txt", "src/edited.md", ".env", "deleted.txt", "src/new.txt"])
        let service = box.service(runner)
        _ = await service.pin(sessionId: "s", projectPath: box.project, relativePath: "notes.txt")
        let items = Self.items(await service.list(sessionId: "s", projectPath: box.project))
        let order: [ArtifactOrigin] = [.pinned, .changedInGit, .buildOutput]
        let ranks = items.map { order.firstIndex(of: $0.origin)! }
        #expect(ranks == ranks.sorted())
        #expect(Set(items.map(\.relativePath)) == ["notes.txt", "src/new.txt", "src/edited.md", "Tool.dmg", "build/Debug/App.app", "build/report.pdf", "dist/site.zip"])
        #expect(items.first?.origin == .pinned)
        let app = try #require(items.first { $0.relativePath == "build/Debug/App.app" })
        #expect(app.isDirectory && app.kind == .appBundle && app.origin == .buildOutput && app.sizeBytes == 5)
        #expect(items.first { $0.relativePath == "src/new.txt" }?.sizeBytes == 1_000)
        let (git, args) = try #require(runner.calls.first)
        #expect(git == GitHardening.sandbox)
        #expect(GitPreflight.command(args) == ArtifactLister.changedCommand)
        #expect(args.contains("core.fsmonitor=false") && args.contains("--no-pager") && args.contains("-z"))
    }

    @Test func gitFailuresListNothingFromGit() async throws {
        let box = try Box()
        defer { box.remove() }
        let failing = ArtifactRunner { _, _ in ProcessResult(status: 128, stdout: Data("src/new.txt".utf8), stderr: Data()) }
        #expect(!Self.items(await box.service(failing).list(sessionId: "s", projectPath: box.project)).contains { $0.origin == .changedInGit })
        let throwing = ArtifactRunner { _, _ in throw ProcessRunnerError.timedOut }
        #expect(!Self.items(await box.service(throwing).list(sessionId: "s", projectPath: box.project)).isEmpty)
    }

    @Test func aListingAlwaysFitsOneLine() throws {
        // The worst case: the longest paths, every byte escaped in JSON.
        let quotes = String(repeating: "\"", count: ArtifactLimits.maxPathBytes)
        let items = (0..<ArtifactLimits.maxListed).map { index in
            ArtifactInfo(
                projectPath: "/Users/me/code/" + quotes.prefix(200), relativePath: String(quotes.dropLast(4)) + "\(index)",
                kind: .text, sizeBytes: .max, modifiedAt: Date(), isDirectory: false, origin: .changedInGit)
        }
        let fitting = ArtifactLister.fitting(items)
        #expect(fitting.count < items.count && !fitting.isEmpty)
        #expect(try LineCodec.encode(ServerMessage.artifacts(sessionId: UUID().uuidString, items: fitting)).count < LineCodec.maxLineBytes)
        #expect(ArtifactLister.fitting(Array(items.prefix(3)), budget: 1).isEmpty)
    }

    @Test func nulSeparatedOutputIsCappedAndDropsInvalidUTF8() {
        var data = Data("a\0".utf8) + Data([0xFF, 0xFE, 0]) + Data("b".utf8)
        #expect(ArtifactLister.parseNulSeparated(data) == ["a", "b"])
        data = Data(Array(repeating: "x", count: 3 * ArtifactLimits.maxListed).joined(separator: "\0").utf8)
        #expect(ArtifactLister.parseNulSeparated(data).count == 2 * ArtifactLimits.maxListed)
    }

    @Test func buildDirectoryWalksStopAtTheVisitCap() throws {
        let box = try Box()
        defer { box.remove() }
        let many = box.base.appendingPathComponent("project/out")
        try FileManager.default.createDirectory(at: many, withIntermediateDirectories: true)
        for index in 0..<(ArtifactLister.maxVisited + 5) {
            FileManager.default.createFile(atPath: many.appendingPathComponent("f\(index).zip").path, contents: nil)
        }
        #expect(ArtifactLister.buildOutputs(box.project).filter { $0.hasPrefix("out/") }.count == ArtifactLister.maxVisited)
        #expect(ArtifactLister.buildOutputs(box.base.appendingPathComponent("missing").path).isEmpty)
    }

    @Test func realGitListsUntrackedAndModifiedFiles() async throws {
        let box = try Box()
        defer { box.remove() }
        let git = SystemProcessRunner(timeout: .seconds(20))
        let gitURL = URL(fileURLWithPath: "/usr/bin/git")
        let project = box.project
        for args in [["init", "-q"], ["add", "src/edited.md"], ["-c", "user.email=t@e", "-c", "user.name=t", "commit", "-qm", "x"]] {
            let result = try await git.run(gitURL, ["-C", project] + args, stdin: nil)
            #expect(result.status == 0)
        }
        try box.write("src/edited.md", "# changed")
        let paths = await ArtifactLister(runner: git, tools: GitFixture.tools(), home: box.home, maxBytes: 1 << 30)
            .list(project: project, pins: []).filter { $0.origin == .changedInGit }.map(\.relativePath)
        // Everything untracked or modified, but never the .env.
        #expect(Set(paths) == [
            "src/edited.md", "src/new.txt", "notes.txt", "Tool.dmg", "build/report.pdf", "dist/site.zip",
            "dist/deep/a/b/too-deep.zip", "build/Debug/App.app/Contents/Info.plist",
        ])
    }

    // MARK: Pins

    @Test func pinsAreValidatedCappedAndRemovable() async throws {
        let box = try Box()
        defer { box.remove() }
        let service = box.service(.standard())
        #expect(Self.error(await service.pin(sessionId: "s", projectPath: box.project, relativePath: ".env")) == .refused)
        #expect(Self.error(await service.pin(sessionId: "s", projectPath: box.project, relativePath: "../x")) == .refused)
        #expect(Self.error(await service.pin(sessionId: "s", projectPath: box.project, relativePath: "missing.txt")) == .notFound)
        _ = await service.pin(sessionId: "s", projectPath: box.project, relativePath: "notes.txt")
        let again = Self.items(await service.pin(sessionId: "s", projectPath: box.project, relativePath: "notes.txt"))
        #expect(again.filter { $0.origin == .pinned }.map(\.relativePath) == ["notes.txt"])
        _ = await service.pin(sessionId: "s", projectPath: box.project, relativePath: "src/new.txt")
        #expect(Self.error(await service.pin(sessionId: "s", projectPath: box.project, relativePath: "src/edited.md")) == .refused)
        let after = Self.items(await service.unpin(sessionId: "s", projectPath: box.project, relativePath: "notes.txt"))
        #expect(after.filter { $0.origin == .pinned }.map(\.relativePath) == ["src/new.txt"])
        // Pins are per session.
        #expect(Self.items(await service.list(sessionId: "other", projectPath: box.project)).allSatisfy { $0.origin != .pinned })
    }

    // MARK: Chunks

    @Test func readsChunksToEOF() async throws {
        let box = try Box()
        defer { box.remove() }
        let service = box.service(.standard(paths: ["src/new.txt"]))
        let id = ArtifactInfo.id(for: "src/new.txt")
        // Unknown ids are looked up by listing again.
        let first = await service.readChunk(client: Self.client, sessionId: "s", projectPath: box.project, artifactId: id, offset: 0, length: 600)
        #expect(first == [.artifactChunk(id: id, offset: 0, data: Data(repeating: UInt8(ascii: "x"), count: 600), eof: false)])
        let last = await service.readChunk(client: Self.client, sessionId: "s", projectPath: box.project, artifactId: id, offset: 600, length: 600)
        #expect(last == [.artifactChunk(id: id, offset: 600, data: Data(repeating: UInt8(ascii: "x"), count: 400), eof: true)])
    }

    @Test func invalidRangesUnknownIdsAndBundlesAreRefused() async throws {
        let box = try Box()
        defer { box.remove() }
        let service = box.service(.standard(paths: ["src/new.txt"]))
        let id = ArtifactInfo.id(for: "src/new.txt")
        for (offset, length) in [(Int64(-1), 1), (0, 0), (0, ArtifactLimits.maxChunkBytes + 1)] {
            let reply = await service.readChunk(client: Self.client, sessionId: "s", projectPath: box.project, artifactId: id, offset: offset, length: length)
            #expect(Self.error(reply) == .refused)
        }
        #expect(Self.error(await service.readChunk(
            client: Self.client, sessionId: "s", projectPath: box.project, artifactId: "nope", offset: 0, length: 1)) == .notFound)
        let app = ArtifactInfo.id(for: "build/Debug/App.app")
        #expect(Self.error(await service.readChunk(
            client: Self.client, sessionId: "s", projectPath: box.project, artifactId: app, offset: 0, length: 1)) == .refused)
    }

    @Test func aFileReplacedAfterListingIsRecheckedOrRefused() async throws {
        let box = try Box()
        defer { box.remove() }
        let service = box.service(.standard(paths: ["src/new.txt"]))
        let id = ArtifactInfo.id(for: "src/new.txt")
        _ = await service.list(sessionId: "s", projectPath: box.project)
        // Swapped for a symlink out of the project: the re-check refuses it.
        let file = box.base.appendingPathComponent("project/src/new.txt")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: "/etc/hosts")
        #expect(Self.error(await service.readChunk(
            client: Self.client, sessionId: "s", projectPath: box.project, artifactId: id, offset: 0, length: 1)) == .refused)
    }

    @Test func aFileChangedBetweenCheckAndReadIsRefused() async throws {
        let box = try Box()
        defer { box.remove() }
        let identity = ArtifactScope.Identity(device: 0, inode: 0)
        let reply = ArtifactService.chunk(id: "i", path: box.base.appendingPathComponent("gone").path, identity: identity, offset: 0, length: 1)
        #expect(Self.error([reply]) == .notFound)
    }

    @Test func chunkReadsAreRateLimitedPerClient() async throws {
        let box = try Box()
        defer { box.remove() }
        let service = box.service(.standard(paths: ["src/new.txt"]), burst: 2)
        let id = ArtifactInfo.id(for: "src/new.txt")
        func read(_ client: UUID) async -> [ServerMessage] {
            await service.readChunk(client: client, sessionId: "s", projectPath: box.project, artifactId: id, offset: 0, length: 1)
        }
        #expect(Self.error(await read(Self.client)) == nil)
        #expect(Self.error(await read(Self.client)) == nil)
        #expect(Self.error(await read(Self.client)) == .rateLimited)
        #expect(Self.error(await read(UUID())) == nil)
        box.clock.advance(by: 1)
        #expect(Self.error(await read(Self.client)) == nil)
        // A disconnect forgets the client's bucket.
        #expect(Self.error(await read(Self.client)) == .rateLimited)
        await service.disconnected(Self.client)
        #expect(Self.error(await read(Self.client)) == nil)
    }

    @Test func aTokenBucketNeverExceedsItsCapacity() {
        let start = Date(timeIntervalSince1970: 0)
        var bucket = TokenBucket(capacity: 1, perSecond: 1, now: start)
        let first = bucket.take(now: start.addingTimeInterval(100))
        let second = bucket.take(now: start.addingTimeInterval(100))
        // A clock going backwards adds nothing.
        let third = bucket.take(now: start)
        #expect(first && !second && !third)
    }

    // MARK: Packed downloads

    @Test func preparesABundleWithDittoAndServesItsChunks() async throws {
        let box = try Box()
        defer { box.remove() }
        let runner = ArtifactRunner.standard()
        let service = box.service(runner)
        let app = ArtifactInfo.id(for: "build/Debug/App.app")
        let replies = await service.prepare(client: Self.client, sessionId: "s", projectPath: box.project, artifactId: app)
        guard case .artifactPrepared(let prepared)? = replies.first else {
            Issue.record("expected a prepared download: \(replies)")
            return
        }
        #expect(prepared.artifactId == app && prepared.sizeBytes == 6)
        #expect(prepared.sha256 == (try ArtifactPacker.sha256(of: box.temp.appendingPathComponent("\(prepared.downloadId)/artifact.zip"))))
        let (ditto, args) = try #require(runner.calls.last)
        #expect(ditto.path == "/usr/bin/ditto")
        #expect(Array(args.prefix(4)) == ["-c", "-k", "--sequesterRsrc", "--keepParent"])
        #expect(args[4].hasSuffix("/build/Debug/App.app"))
        #expect(args[5].hasPrefix(box.temp.path))
        let attributes = try FileManager.default.attributesOfItem(atPath: box.temp.path)
        #expect((attributes[.posixPermissions] as? Int) == 0o700)
        let chunk = await service.readDownload(client: Self.client, downloadId: prepared.downloadId, offset: 0, length: 100)
        #expect(chunk == [.artifactChunk(id: prepared.downloadId.uuidString, offset: 0, data: Data("PK-zip".utf8), eof: true)])
        // Another client cannot read it.
        #expect(Self.error(await service.readDownload(client: UUID(), downloadId: prepared.downloadId, offset: 0, length: 1)) == .unknownDownload)
        #expect(Self.error(await service.readDownload(client: Self.client, downloadId: prepared.downloadId, offset: 0, length: 0)) == .refused)
        // Release deletes it (and only its owner may).
        await service.release(client: UUID(), downloadId: prepared.downloadId)
        #expect(await service.preparedCount == 1)
        await service.release(client: Self.client, downloadId: prepared.downloadId)
        #expect(await service.preparedCount == 0)
        #expect(!FileManager.default.fileExists(atPath: box.temp.appendingPathComponent(prepared.downloadId.uuidString).path))
    }

    @Test func packedDownloadsExpireAndAreDeletedOnDisconnect() async throws {
        let box = try Box()
        defer { box.remove() }
        let service = box.service(.standard())
        let app = ArtifactInfo.id(for: "build/Debug/App.app")
        func prepare(_ client: UUID = Self.client) async -> PreparedDownload? {
            guard case .artifactPrepared(let prepared)? = await service.prepare(
                client: client, sessionId: "s", projectPath: box.project, artifactId: app).first else { return nil }
            return prepared
        }
        let old = try #require(await prepare())
        box.clock.advance(by: 3_601)
        #expect(Self.error(await service.readDownload(client: Self.client, downloadId: old.downloadId, offset: 0, length: 1)) == .unknownDownload)
        // At most two per client: the oldest goes.
        let first = try #require(await prepare())
        box.clock.advance(by: 1)
        _ = await prepare()
        box.clock.advance(by: 1)
        _ = await prepare()
        #expect(await service.preparedCount == 2)
        #expect(Self.error(await service.readDownload(client: Self.client, downloadId: first.downloadId, offset: 0, length: 1)) == .unknownDownload)
        _ = await prepare(UUID())
        await service.disconnected(Self.client)
        #expect(await service.preparedCount == 1)
    }

    @Test func preparingRefusesFilesSecretsAndBrokenPacks() async throws {
        let box = try Box()
        defer { box.remove() }
        let file = ArtifactInfo.id(for: "src/new.txt")
        let app = ArtifactInfo.id(for: "build/Debug/App.app")
        let service = box.service(.standard(paths: ["src/new.txt"]))
        #expect(Self.error(await service.prepare(client: Self.client, sessionId: "s", projectPath: box.project, artifactId: file)) == .refused)
        #expect(Self.error(await service.prepare(client: Self.client, sessionId: "s", projectPath: box.project, artifactId: "nope")) == .notFound)
        // ditto exits non-zero.
        let failing = ArtifactRunner { executable, _ in
            executable == GitHardening.sandbox ? ArtifactRunner.ok() : ProcessResult(status: 1, stdout: Data(), stderr: Data())
        }
        #expect(Self.error(await box.service(failing).prepare(client: Self.client, sessionId: "s", projectPath: box.project, artifactId: app)) == .failed)
        // ditto "succeeds" without writing the zip.
        let silent = box.service(.standard(zipBytes: nil))
        #expect(Self.error(await silent.prepare(client: Self.client, sessionId: "s", projectPath: box.project, artifactId: app)) == .failed)
        // The zip comes out over the cap (the bundle itself is 5 bytes).
        let big = box.service(.standard(zipBytes: Data(repeating: 1, count: 64)), maxBytes: 32)
        #expect(Self.error(await big.prepare(client: Self.client, sessionId: "s", projectPath: box.project, artifactId: app)) == .tooLarge)
        // The temporary root cannot be created.
        try? FileManager.default.removeItem(at: box.temp)
        try Data().write(to: box.temp)
        #expect(Self.error(await service.prepare(client: Self.client, sessionId: "s", projectPath: box.project, artifactId: app)) == .failed)
    }

    @Test func oneClientPreparesOneBundleAtATime() async throws {
        let box = try Box()
        defer { box.remove() }
        let gate = BlockingGate()
        let runner = ArtifactRunner { executable, args in
            guard executable.lastPathComponent == "ditto" else { return ArtifactRunner.ok() }
            gate.wait()
            try Data("zip".utf8).write(to: URL(fileURLWithPath: args.last!))
            return ArtifactRunner.ok()
        }
        let service = box.service(runner)
        let app = ArtifactInfo.id(for: "build/Debug/App.app")
        let first = Task { await service.prepare(client: Self.client, sessionId: "s", projectPath: box.project, artifactId: app) }
        #expect(await eventually { runner.calls.contains { $0.0.lastPathComponent == "ditto" } })
        #expect(Self.error(await service.prepare(client: Self.client, sessionId: "s", projectPath: box.project, artifactId: app)) == .busy)
        gate.open()
        guard case .artifactPrepared? = await first.value.first else {
            Issue.record("expected the first to finish")
            return
        }
    }

    @Test func realDittoPacksABundle() async throws {
        let box = try Box()
        defer { box.remove() }
        var config = ArtifactService.Configuration(
            gitRunner: ArtifactRunner.standard(), git: .fake, packRunner: SystemProcessRunner(timeout: .seconds(30)),
            tempRoot: box.temp, home: box.home, clock: { Date() })
        config.maxPreparedPerClient = 1
        let service = ArtifactService(config)
        let replies = await service.prepare(
            client: Self.client, sessionId: "s", projectPath: box.project, artifactId: ArtifactInfo.id(for: "build/Debug/App.app"))
        guard case .artifactPrepared(let prepared)? = replies.first else {
            Issue.record("expected a prepared download: \(replies)")
            return
        }
        #expect(prepared.sizeBytes > 0)
        await service.disconnected(Self.client)
    }

    @Test func describesEveryRefusal() {
        for refusal in [ArtifactScope.Refusal.invalidPath, .outside, .sensitive, .notFound, .notServable, .tooLarge] {
            #expect(!ArtifactService.describe(refusal).isEmpty)
        }
        let live = ArtifactService.Configuration.live(home: "/Users/tester", git: .fake)
        #expect(live.home == "/Users/tester")
        #expect(live.tempRoot.lastPathComponent.hasPrefix("mc-artifacts-"))
        #expect(abs(live.clock().timeIntervalSinceNow) < 60)
    }
}

/// A one-shot gate a blocking fake process waits on.
final class BlockingGate: Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    func wait() { semaphore.wait() }
    func open() { semaphore.signal() }
}

/// The engine hands artifact requests to its service with the connection's client id.
@Suite struct HostEngineArtifactTests {
    /// Packing answers in the background: a request sent after it is answered first.
    @Test func packingDoesNotHoldUpTheConnection() async throws {
        try await withHarness { h in
            try h.addSession()
            let gate = BlockingGate()
            let runner = ArtifactRunner { executable, args in
                guard executable.lastPathComponent == "ditto" else { return ArtifactRunner.ok() }
                gate.wait()
                try Data("zip".utf8).write(to: URL(fileURLWithPath: args.last!))
                return ArtifactRunner.ok()
            }
            let app = URL(fileURLWithPath: h.projectPath).appendingPathComponent("build/A.app/Contents")
            try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
            try Data("p".utf8).write(to: app.appendingPathComponent("Info.plist"))
            let clock = h.clock
            await h.engine.useArtifacts(ArtifactService(.init(
                gitRunner: runner, git: .fake, packRunner: runner, tempRoot: h.base.appendingPathComponent("artifacts"), home: h.base.path,
                clock: { clock.now })))
            let control = try ControlServer(engine: h.engine, path: h.paths.controlSocket.path)
            try control.start()
            defer { control.stop() }
            let connection = try await UnixSocketClient.connect(path: h.paths.controlSocket.path)
            let id = ArtifactInfo.id(for: "build/A.app")
            try await send(ClientMessage.prepareArtifactDownload(sessionId: "s-1", artifactId: id), on: connection)
            try await send(ClientMessage.interrupt(sessionId: "nope"), on: connection)
            #expect(try await readMessage(ServerMessage.self, from: connection) == .error("unknown session"))
            gate.open()
            guard case .artifactPrepared(let prepared)? = try await readMessage(ServerMessage.self, from: connection) else {
                Issue.record("expected the packed bundle")
                return
            }
            #expect(prepared.artifactId == id)
            await connection.close()
            // The connection ended: what it prepared is deleted.
            #expect(await eventually { !FileManager.default.fileExists(atPath: h.base.appendingPathComponent("artifacts/\(prepared.downloadId)").path) })
        }
    }

    @Test func artifactRequestsNeedAKnownSessionAndReachTheService() async throws {
        try await withHarness { h in
            try h.addSession()
            try Data("x".utf8).write(to: URL(fileURLWithPath: h.projectPath).appendingPathComponent("a.txt"))
            let temp = h.base.appendingPathComponent("artifacts")
            let clock = h.clock
            await h.engine.useArtifacts(ArtifactService(.init(
                gitRunner: ArtifactRunner.standard(paths: ["a.txt"]), git: .fake, packRunner: ArtifactRunner.standard(), tempRoot: temp,
                home: h.base.path, clock: { clock.now })))
            let id = ArtifactInfo.id(for: "a.txt")
            #expect(await h.engine.handle(.listArtifacts(sessionId: "nope")) == [.error("unknown session")])
            let listed = await h.engine.handle(.listArtifacts(sessionId: "s-1"))
            #expect(ArtifactServiceTests.items(listed).map(\.relativePath) == ["a.txt"])
            let client = UUID()
            #expect(await h.engine.handle(.readArtifactChunk(sessionId: "s-1", artifactId: id, offset: 0, length: 10), client: client)
                == [.artifactChunk(id: id, offset: 0, data: Data("x".utf8), eof: true)])
            let pinned = await h.engine.handle(.pinArtifact(sessionId: "s-1", relativePath: "a.txt"), client: client)
            #expect(ArtifactServiceTests.items(pinned).first?.origin == .pinned)
            let unpinned = await h.engine.handle(.unpinArtifact(sessionId: "s-1", relativePath: "a.txt"), client: client)
            #expect(ArtifactServiceTests.items(unpinned).first?.origin == .changedInGit)
            #expect(ArtifactServiceTests.error(await h.engine.handle(
                .prepareArtifactDownload(sessionId: "s-1", artifactId: id), client: client)) == .refused)
            let download = UUID()
            #expect(ArtifactServiceTests.error(await h.engine.handle(
                .readDownloadChunk(downloadId: download, offset: 0, length: 1), client: client)) == .unknownDownload)
            #expect(await h.engine.handle(.releaseArtifactDownload(downloadId: download), client: client).isEmpty)
            await h.engine.clientDisconnected(client)
            // Other messages are refused here: none skips the ordinary handler's checks this way.
            #expect(await h.engine.handle(.interrupt(sessionId: "nope"), client: client) == [.error(ControlServer.unsupportedMessage)])
        }
    }
}
