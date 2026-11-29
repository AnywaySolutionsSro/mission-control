import Foundation
import MCCore
import MCProtocol

/// Serves session artifacts to clients: listings, pins, chunked reads and packed bundles.
///
/// Security: an artifact is named by its id, which must be in the session's listing; its
/// path is re-checked with `ArtifactScope` on every read (inside the project by path and
/// identity, no symlink escape, no secrets, regular files or bundles only, ≤ 2 GiB), and the
/// file read is re-identified by device and inode. The one other root is the session's own
/// Claude Code scratchpad (A2, `ClaudeScratchpad`), held to the same checks. Chunks are ≤ 512 KiB and rate-limited per
/// client. Packed bundles live in a private (0700) temporary directory, belong to the client
/// that asked, and are deleted on release, on disconnect, or after an hour.
///
/// Pins are kept in memory per session: they are lost when the host restarts (the files
/// usually show up again as changed in git or as build outputs).
public actor ArtifactService {
    public struct Configuration: Sendable {
        public var gitRunner: any ProcessRunning
        /// The host's git, which `gitRunner` runs.
        public var git: GitTools
        public var packRunner: any ProcessRunning
        /// Where packed downloads are written (created 0700).
        public var tempRoot: URL
        public var home: String
        public var clock: @Sendable () -> Date
        /// Chunk reads a client may make at once, and per second after that.
        public var burst: Double = 32
        public var readsPerSecond: Double = 32
        public var preparedLifetime: TimeInterval = 3_600
        /// Packed downloads one client may hold; the oldest goes first.
        public var maxPreparedPerClient = 3
        public var maxPins = 100
        /// The largest file or packed bundle served.
        public var maxBytes = ArtifactLimits.maxDownloadBytes
        /// Where Claude Code keeps its per-session scratchpads, and who must own them (A2).
        public var scratchpadBase = ClaudeScratchpad.defaultBase()
        public var scratchpadOwner = getuid()

        public init(
            gitRunner: any ProcessRunning, git: GitTools, packRunner: any ProcessRunning, tempRoot: URL, home: String,
            clock: @escaping @Sendable () -> Date
        ) {
            self.gitRunner = gitRunner
            self.git = git
            self.packRunner = packRunner
            self.tempRoot = tempRoot
            self.home = home
            self.clock = clock
        }

        /// git bounded to 5 s and 1 MiB of output; ditto to 10 minutes. `home` is the home
        /// folder the lister treats as the user's; `git` is the host's.
        public static func live(home: String, git: GitTools) -> Configuration {
            Configuration(
                gitRunner: SystemProcessRunner(timeout: .seconds(5), outputLimit: 1 << 20), git: git,
                packRunner: SystemProcessRunner(timeout: .seconds(600)),
                tempRoot: FileManager.default.temporaryDirectory.appendingPathComponent("mc-artifacts-\(getuid())"),
                home: home,
                clock: Date.init
            )
        }
    }

    /// The client for messages that arrive without one (handled outside a control connection).
    public static let sharedClient = UUID(uuidString: "00000000-0000-0000-0000-00000000A1A1")!

    struct Prepared {
        let owner: UUID
        let directory: URL
        let zip: String
        let identity: ArtifactScope.Identity
        let createdAt: Date
    }

    private let config: Configuration
    private let lister: ArtifactLister
    private let packer: ArtifactPacker
    private var pins: [String: [String]] = [:]
    /// Per session, the artifact ids last listed, their roots and relative paths.
    private var served: [String: [String: (root: ArtifactRoot, path: String)]] = [:]
    private var prepared: [UUID: Prepared] = [:]
    private var preparing: Set<UUID> = []
    private var buckets: [UUID: TokenBucket] = [:]

    public init(_ config: Configuration) {
        self.config = config
        lister = ArtifactLister(runner: config.gitRunner, tools: config.git, home: config.home, maxBytes: config.maxBytes)
        packer = ArtifactPacker(runner: config.packRunner)
    }

    // MARK: - Listing and pins

    public func list(sessionId: String, roots: ArtifactRoots) async -> [ServerMessage] {
        [.artifacts(sessionId: sessionId, items: await relist(sessionId, roots))]
    }

    /// Pins are project paths only.
    public func pin(sessionId: String, roots: ArtifactRoots, relativePath: String) async -> [ServerMessage] {
        let current = pins[sessionId] ?? []
        guard !current.contains(relativePath) else { return await list(sessionId: sessionId, roots: roots) }
        guard current.count < config.maxPins else {
            return [.artifactError(id: ArtifactInfo.id(for: relativePath), code: .refused, message: "too many pinned files")]
        }
        if case .failure(let refusal) = scope(roots.project).check(relativePath) {
            return [.artifactError(id: ArtifactInfo.id(for: relativePath), code: refusal.code, message: Self.describe(refusal))]
        }
        pins[sessionId] = current + [relativePath]
        return await list(sessionId: sessionId, roots: roots)
    }

    public func unpin(sessionId: String, roots: ArtifactRoots, relativePath: String) async -> [ServerMessage] {
        pins[sessionId] = pins[sessionId]?.filter { $0 != relativePath }
        return await list(sessionId: sessionId, roots: roots)
    }

    private func relist(_ sessionId: String, _ roots: ArtifactRoots) async -> [ArtifactInfo] {
        let items = await lister.list(
            project: roots.project, pins: pins[sessionId] ?? [], scratchpad: scratchpad(roots), mentions: await roots.mentions())
        served[sessionId] = items.reduce(into: [:]) { $0[$1.id] = ($1.root ?? .project, $1.relativePath) }
        return items
    }

    /// The checked target of a listed artifact (listing again once when the id is unknown).
    /// A scratchpad artifact's folder is found and checked again, every time.
    private func target(_ sessionId: String, _ roots: ArtifactRoots, _ artifactId: String) async -> Result<ArtifactScope.Target, ArtifactScope.Refusal> {
        if served[sessionId]?[artifactId] == nil { _ = await relist(sessionId, roots) }
        guard let listed = served[sessionId]?[artifactId],
              let folder = listed.root == .project ? roots.project : scratchpad(roots)
        else { return .failure(.notFound) }
        return scope(folder).check(listed.path)
    }

    private func scope(_ folder: String) -> ArtifactScope {
        ArtifactScope(projectRoot: folder, home: config.home, maxBytes: config.maxBytes)
    }

    private func scratchpad(_ roots: ArtifactRoots) -> String? {
        ClaudeScratchpad.root(transcript: roots.transcript, base: config.scratchpadBase, uid: config.scratchpadOwner)
    }

    // MARK: - Reading

    public func readChunk(
        client: UUID, sessionId: String, roots: ArtifactRoots, artifactId: String, offset: Int64, length: Int
    ) async -> [ServerMessage] {
        if let refused = admit(client, id: artifactId, offset: offset, length: length) { return [refused] }
        switch await target(sessionId, roots, artifactId) {
        case .failure(let refusal):
            return [.artifactError(id: artifactId, code: refusal.code, message: Self.describe(refusal))]
        case .success(.bundle):
            return [.artifactError(id: artifactId, code: .refused, message: "prepare a bundle before reading it")]
        case .success(.file(let path, _, _, let identity)):
            return [Self.chunk(id: artifactId, path: path, identity: identity, offset: offset, length: length)]
        }
    }

    public func readDownload(client: UUID, downloadId: UUID, offset: Int64, length: Int) -> [ServerMessage] {
        let id = downloadId.uuidString
        if let refused = admit(client, id: id, offset: offset, length: length) { return [refused] }
        sweep()
        guard let entry = prepared[downloadId], entry.owner == client else {
            return [.artifactError(id: id, code: .unknownDownload, message: "download expired, prepare it again")]
        }
        return [Self.chunk(id: id, path: entry.zip, identity: entry.identity, offset: offset, length: length)]
    }

    /// A refusal when the range is invalid or the client reads too fast; nil to go on.
    private func admit(_ client: UUID, id: String, offset: Int64, length: Int) -> ServerMessage? {
        guard offset >= 0, length > 0, length <= ArtifactLimits.maxChunkBytes else {
            return .artifactError(id: id, code: .refused, message: "invalid range")
        }
        let now = config.clock()
        var bucket = buckets[client] ?? TokenBucket(capacity: config.burst, perSecond: config.readsPerSecond, now: now)
        let allowed = bucket.take(now: now)
        buckets[client] = bucket
        return allowed ? nil : .artifactError(id: id, code: .rateLimited, message: "too many reads, slow down")
    }

    static func chunk(id: String, path: String, identity: ArtifactScope.Identity, offset: Int64, length: Int) -> ServerMessage {
        do {
            let (data, eof) = try ArtifactScope.read(path, identity: identity, offset: offset, length: length)
            return .artifactChunk(id: id, offset: offset, data: data, eof: eof)
        } catch {
            return .artifactError(id: id, code: .notFound, message: "the file changed, list again")
        }
    }

    // MARK: - Packed downloads

    public func prepare(client: UUID, sessionId: String, roots: ArtifactRoots, artifactId: String) async -> [ServerMessage] {
        sweep()
        guard !preparing.contains(client) else {
            return [.artifactError(id: artifactId, code: .busy, message: "already preparing a download")]
        }
        preparing.insert(client)
        defer { preparing.remove(client) }
        switch await target(sessionId, roots, artifactId) {
        case .failure(let refusal):
            return [.artifactError(id: artifactId, code: refusal.code, message: Self.describe(refusal))]
        case .success(.file):
            return [.artifactError(id: artifactId, code: .refused, message: "files are read directly")]
        case .success(.bundle(let path, _, _)):
            return [await pack(path, artifactId: artifactId, client: client)]
        }
    }

    private func pack(_ source: String, artifactId: String, client: UUID) async -> ServerMessage {
        let downloadId = UUID()
        let directory = config.tempRoot.appendingPathComponent(downloadId.uuidString)
        let zip = directory.appendingPathComponent("artifact.zip")
        do {
            let privateDir: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
            try FileManager.default.createDirectory(at: config.tempRoot, withIntermediateDirectories: true, attributes: privateDir)
            try FileManager.default.setAttributes(privateDir, ofItemAtPath: config.tempRoot.path)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: privateDir)
            try await packer.pack(source, into: zip)
            let checked = ArtifactScope(projectRoot: directory.path, home: config.home, maxBytes: config.maxBytes)
                .check(zip.lastPathComponent)
            guard case .success(.file(_, let size, _, let identity)) = checked else {
                try? FileManager.default.removeItem(at: directory)
                let tooLarge = checked == .failure(.tooLarge)
                return .artifactError(
                    id: artifactId, code: tooLarge ? .tooLarge : .failed,
                    message: tooLarge ? "the packed bundle is over 2 GiB" : "could not pack the bundle")
            }
            let sha = try ArtifactPacker.sha256(of: zip)
            evictOldest(of: client)
            prepared[downloadId] = Prepared(
                owner: client, directory: directory, zip: zip.path, identity: identity, createdAt: config.clock())
            return .artifactPrepared(PreparedDownload(artifactId: artifactId, downloadId: downloadId, sizeBytes: size, sha256: sha))
        } catch {
            try? FileManager.default.removeItem(at: directory)
            return .artifactError(id: artifactId, code: .failed, message: "could not pack the bundle")
        }
    }

    private func evictOldest(of client: UUID) {
        let mine = prepared.filter { $0.value.owner == client }.sorted { $0.value.createdAt < $1.value.createdAt }
        for (id, _) in mine.prefix(max(0, mine.count - config.maxPreparedPerClient + 1)) {
            remove(id)
        }
    }

    public func release(client: UUID, downloadId: UUID) {
        guard prepared[downloadId]?.owner == client else { return }
        remove(downloadId)
    }

    /// Deletes everything the client prepared and forgets its rate limit.
    public func disconnected(_ client: UUID) {
        for (id, entry) in prepared where entry.owner == client {
            remove(id)
        }
        buckets[client] = nil
    }

    private func sweep() {
        let now = config.clock()
        for (id, entry) in prepared where now.timeIntervalSince(entry.createdAt) > config.preparedLifetime {
            remove(id)
        }
    }

    private func remove(_ id: UUID) {
        _ = prepared.removeValue(forKey: id).map { try? FileManager.default.removeItem(at: $0.directory) }
    }

    static func describe(_ refusal: ArtifactScope.Refusal) -> String {
        switch refusal {
        case .invalidPath: "not a valid project path"
        case .outside: "outside the project"
        case .sensitive: "sensitive files are never served"
        case .notFound: "not found"
        case .notServable: "only files and app bundles can be served"
        case .tooLarge: "over the 2 GiB limit"
        }
    }

    // MARK: - Test hooks

    var preparedCount: Int { prepared.count }
}
