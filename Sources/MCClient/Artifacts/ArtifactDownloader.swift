import CryptoKit
import Foundation
import MCProtocol

public struct ArtifactProgress: Sendable, Equatable {
    public let received: Int64
    public let total: Int64

    public init(received: Int64, total: Int64) {
        self.received = received
        self.total = total
    }

    /// 0…1; 1 when the total is unknown or zero.
    public var fraction: Double {
        total > 0 ? min(1, Double(received) / Double(total)) : 1
    }
}

public enum ArtifactTransferError: Error, Equatable, Sendable {
    case host(ArtifactErrorCode, String)
    /// No answer in time (the connection may have dropped).
    case timedOut
    case notConnected
    /// The host answered with something that does not fit the request.
    case protocolViolation
    case checksumMismatch
    /// The zip holds entries outside the bundle, or did not unpack to it.
    case unsafeArchive
    case tooManyRetries
    case alreadyDownloading

    /// Worth asking again after a pause, from the same offset.
    var isRetryable: Bool {
        switch self {
        case .timedOut, .notConnected: true
        case .host(let code, _): code.isTransient
        default: false
        }
    }
}

/// Downloads artifacts from the host over the control connection: chunks are pulled one
/// at a time (resuming from the last offset after a timeout or a dropped connection),
/// written to `<root>/<project>/<relative path>` without ever overwriting (a taken name gets
/// " 2", " 3", …), bundles are packed by the host, checked against their SHA-256, vetted and
/// unpacked with `ditto`. Cancelling the calling task stops the download and removes its
/// partial files.
public actor ArtifactDownloader {
    public typealias Send = @Sendable (ClientMessage) async throws -> Void

    public struct Timing: Sendable {
        public var replyTimeout: Duration
        /// Packing a large bundle can take minutes.
        public var prepareTimeout: Duration
        public var retryDelay: Duration
        /// Consecutive failed attempts before giving up.
        public var maxRetries: Int
        /// Times each chunk, to size the next one (`ChunkPacer`).
        public var now: @Sendable () -> ContinuousClock.Instant

        public init(
            replyTimeout: Duration = .seconds(30), prepareTimeout: Duration = .seconds(900),
            retryDelay: Duration = .seconds(2), maxRetries: Int = 30,
            now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
        ) {
            self.replyTimeout = replyTimeout
            self.prepareTimeout = prepareTimeout
            self.retryDelay = retryDelay
            self.maxRetries = maxRetries
            self.now = now
        }
    }

    enum Reply: Sendable {
        case chunk(offset: Int64, data: Data, eof: Bool)
        case prepared(PreparedDownload)
        case failure(ArtifactErrorCode, String)
    }

    private struct Waiter {
        let token: UUID
        /// The offset a chunk reply must carry; a chunk for another offset is a stale answer
        /// to an earlier, timed-out request and is ignored.
        let offset: Int64?
        let continuation: CheckedContinuation<Reply, any Error>
        let timer: Task<Void, Never>
    }

    /// `~/Downloads/Octopod`.
    public static var defaultRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads", isDirectory: true)
            .appendingPathComponent("Octopod", isDirectory: true)
    }

    static let partSuffix = ".mcdownload"
    static let maxNameBytes = 200
    static let maxSuffix = 999

    private let root: URL
    private let send: Send
    private let extractor: any ArchiveExtracting
    private let timing: Timing
    private var waiters: [String: Waiter] = [:]
    private var active: Set<String> = []

    public init(
        root: URL = ArtifactDownloader.defaultRoot, timing: Timing = Timing(),
        extractor: any ArchiveExtracting = DittoExtractor(), send: @escaping Send
    ) {
        self.root = root
        self.timing = timing
        self.extractor = extractor
        self.send = send
    }

    // MARK: - Replies

    /// Feeds a host message to the transfer waiting for it; others are ignored.
    public func receive(_ message: ServerMessage) {
        switch message {
        case .artifactChunk(let id, let offset, let data, let eof):
            guard waiters[id]?.offset == offset else { return }
            resolve(id, with: .success(.chunk(offset: offset, data: data, eof: eof)))
        case .artifactPrepared(let prepared):
            resolve(prepared.artifactId, with: .success(.prepared(prepared)))
        case .artifactError(let id, let code, let text):
            resolve(id, with: .success(.failure(code, text)))
        default:
            return
        }
    }

    private func resolve(_ key: String, token: UUID? = nil, with result: Result<Reply, any Error>) {
        guard let waiter = waiters[key], token == nil || token == waiter.token else { return }
        waiters[key] = nil
        waiter.timer.cancel()
        waiter.continuation.resume(with: result)
    }

    /// Sends `message` and waits for the reply keyed `key`, at most `timeout`.
    private func request(_ message: ClientMessage, key: String, offset: Int64? = nil, timeout: Duration) async throws -> Reply {
        let token = UUID()
        let send = send
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timer = Task {
                    try? await Task.sleep(for: timeout)
                    self.resolve(key, token: token, with: .failure(ArtifactTransferError.timedOut))
                }
                waiters[key] = Waiter(token: token, offset: offset, continuation: continuation, timer: timer)
                Task {
                    do {
                        try await send(message)
                    } catch {
                        self.resolve(key, token: token, with: .failure(ArtifactTransferError.notConnected))
                    }
                }
            }
        } onCancel: {
            Task { await self.resolve(key, token: token, with: .failure(CancellationError())) }
        }
    }

    /// Runs `body`, pausing and retrying on retryable failures, up to `maxRetries` in a row.
    private func retrying<T>(failures: Int = 0, _ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error as ArtifactTransferError where error.isRetryable {
            guard failures < timing.maxRetries else { throw ArtifactTransferError.tooManyRetries }
            try await Task.sleep(for: timing.retryDelay)
            return try await retrying(failures: failures + 1, body)
        }
    }

    // MARK: - Downloading

    /// Downloads `artifact` and returns where it was saved.
    public func download(
        _ artifact: ArtifactInfo, sessionId: String, progress: @escaping @Sendable (ArtifactProgress) -> Void = { _ in }
    ) async throws -> URL {
        guard active.insert(artifact.id).inserted else { throw ArtifactTransferError.alreadyDownloading }
        defer { active.remove(artifact.id) }
        let folder = try folder(for: artifact)
        let name = Self.safeName(artifact.name)
        let part = folder.appendingPathComponent("." + name + Self.partSuffix)
        defer { try? FileManager.default.removeItem(at: part) }
        guard artifact.isDirectory else {
            try Self.createEmpty(part)
            _ = try await fetch(into: part, key: artifact.id, limit: ArtifactLimits.maxDownloadBytes, total: artifact.sizeBytes, progress: progress) {
                .readArtifactChunk(sessionId: sessionId, artifactId: artifact.id, offset: $0, length: $1)
            }
            return try Self.place(part, named: name, in: folder)
        }
        try FileManager.default.createDirectory(at: part, withIntermediateDirectories: false)
        return try await downloadBundle(artifact, sessionId: sessionId, staging: part, name: name, folder: folder, progress: progress)
    }

    private func downloadBundle(
        _ artifact: ArtifactInfo, sessionId: String, staging: URL, name: String, folder: URL,
        progress: @escaping @Sendable (ArtifactProgress) -> Void
    ) async throws -> URL {
        let zip = staging.appendingPathComponent("artifact.zip")
        try Self.createEmpty(zip)
        var prepared = try await prepare(artifact, sessionId: sessionId)
        var restarts = 0
        while true {
            do {
                let downloadId = prepared.downloadId
                _ = try await fetch(into: zip, key: downloadId.uuidString, limit: prepared.sizeBytes, total: prepared.sizeBytes, progress: progress) {
                    .readDownloadChunk(downloadId: downloadId, offset: $0, length: $1)
                }
                break
            } catch ArtifactTransferError.host(.unknownDownload, _) {
                // The host dropped the packed zip (reconnect or expiry): pack again, and keep
                // what was received only if the new zip is the same one.
                restarts += 1
                guard restarts <= timing.maxRetries else { throw ArtifactTransferError.tooManyRetries }
                let again = try await prepare(artifact, sessionId: sessionId)
                if again.sha256 != prepared.sha256 || again.sizeBytes != prepared.sizeBytes { try Self.createEmpty(zip) }
                prepared = again
            }
        }
        try? await send(.releaseArtifactDownload(downloadId: prepared.downloadId))
        guard try Self.sha256(of: zip) == prepared.sha256 else { throw ArtifactTransferError.checksumMismatch }
        return try await unpack(zip, bundle: artifact.name, as: name, staging: staging, folder: folder)
    }

    private func prepare(_ artifact: ArtifactInfo, sessionId: String) async throws -> PreparedDownload {
        try await retrying {
            let reply = try await request(
                .prepareArtifactDownload(sessionId: sessionId, artifactId: artifact.id), key: artifact.id,
                timeout: timing.prepareTimeout)
            switch reply {
            case .prepared(let prepared) where prepared.sizeBytes <= ArtifactLimits.maxDownloadBytes:
                return prepared
            case .failure(let code, let text):
                throw ArtifactTransferError.host(code, text)
            default:
                throw ArtifactTransferError.protocolViolation
            }
        }
    }

    /// Appends chunks to `file` from its current size until the host says EOF. Returns the size.
    /// Each chunk is asked for at the size the link has been taking in good time (`ChunkPacer`).
    private func fetch(
        into file: URL, key: String, limit: Int64, total: Int64, progress: @escaping @Sendable (ArtifactProgress) -> Void,
        request makeRequest: (Int64, Int) -> ClientMessage
    ) async throws -> Int64 {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var offset = Int64(try handle.seekToEnd())
        var eof = false
        var pacer = ChunkPacer(maximumBytes: ArtifactLimits.maxChunkBytes)
        while !eof {
            let length = pacer.bytes
            let asked = timing.now()
            let (data, end) = try await retrying {
                try Self.chunk(await request(makeRequest(offset, length), key: key, offset: offset, timeout: timing.replyTimeout))
            }
            pacer.record(bytes: data.count, took: timing.now() - asked)
            guard data.count <= length, !data.isEmpty || end,
                  offset + Int64(data.count) <= limit
            else { throw ArtifactTransferError.protocolViolation }
            try handle.write(contentsOf: data)
            offset += Int64(data.count)
            progress(ArtifactProgress(received: offset, total: max(total, offset)))
            eof = end
        }
        return offset
    }

    /// A chunk's data and EOF flag; a refusal or any other reply throws.
    private static func chunk(_ reply: Reply) throws -> (Data, Bool) {
        switch reply {
        case .chunk(_, let data, let eof): return (data, eof)
        case .failure(let code, let text): throw ArtifactTransferError.host(code, text)
        case .prepared: throw ArtifactTransferError.protocolViolation
        }
    }

    /// Unpacks a vetted zip in `staging` and moves the bundle into `folder`.
    private func unpack(_ zip: URL, bundle: String, as name: String, staging: URL, folder: URL) async throws -> URL {
        let entries = try await extractor.entries(of: zip)
        guard Self.isSafeArchive(entries, bundle: bundle) else {
            throw ArtifactTransferError.unsafeArchive
        }
        let out = staging.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        try await extractor.extract(zip, into: out)
        let unpacked = out.appendingPathComponent(bundle)
        guard FileManager.default.fileExists(atPath: unpacked.path) else { throw ArtifactTransferError.unsafeArchive }
        return try Self.place(unpacked, named: name, in: folder)
    }

    /// Every entry is safe, and no entry lies beneath a non-directory entry: a symlink in the
    /// zip could otherwise carry a later entry out of the unpacking directory.
    static func isSafeArchive(_ entries: [String], bundle: String) -> Bool {
        let leaves = Set(entries.filter { !$0.hasSuffix("/") })
        return !entries.isEmpty && entries.allSatisfy { entry in
            let components = entry.split(separator: "/")
            let parents = (1..<max(components.count, 1)).map { components.prefix($0).joined(separator: "/") }
            return isSafeEntry(entry, bundle: bundle) && !parents.contains(where: leaves.contains)
        }
    }

    /// An entry of `bundle` (as `ditto --keepParent` writes it) or of its sequestered
    /// resource forks; never absolute and never climbing with `..`.
    static func isSafeEntry(_ entry: String, bundle: String) -> Bool {
        let components = entry.split(separator: "/", omittingEmptySubsequences: false)
        guard !entry.hasPrefix("/"), !components.contains(".."), let first = components.first else { return false }
        return first == bundle || first == "__MACOSX"
    }

    // MARK: - Files

    /// `<root>/<project name>/<relative directories>`, created as needed; every component
    /// made safe.
    private func folder(for artifact: ArtifactInfo) throws -> URL {
        let project = Self.safeName((artifact.projectPath as NSString).lastPathComponent)
        let directories = artifact.relativePath.split(separator: "/").dropLast().map { Self.safeName(String($0)) }
        let folder = ([project] + directories).reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// A single, visible path component: separators, NUL and control characters replaced,
    /// `.`/`..` and leading dots neutralised, length capped.
    static func safeName(_ raw: String) -> String {
        var name = String(String.UnicodeScalarView(raw.unicodeScalars.map { scalar in
            scalar == "/" || scalar == ":" || scalar.value < 0x20 || scalar.value == 0x7F ? "_" : scalar
        }))
        if name.hasPrefix(".") { name = "_" + name.dropFirst() }
        while name.utf8.count > maxNameBytes { name.removeLast() }
        return name.isEmpty ? "_" : name
    }

    static func createEmpty(_ file: URL) throws {
        guard FileManager.default.createFile(atPath: file.path, contents: Data()) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    /// Moves `source` to `folder/name`, or `name 2`, `name 3`, … — never replacing anything.
    static func place(_ source: URL, named name: String, in folder: URL) throws -> URL {
        for candidate in candidates(for: name) {
            let target = folder.appendingPathComponent(candidate)
            if renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 { return target }
            guard errno == EEXIST else { throw CocoaError(.fileWriteUnknown) }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    /// `name`, then `stem 2.ext`, … `stem 999.ext`.
    static func candidates(for name: String) -> [String] {
        let ext = (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        return [name] + (2...maxSuffix).map { ext.isEmpty ? "\(stem) \($0)" : "\(stem) \($0).\(ext)" }
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let block = try handle.read(upToCount: 1 << 20), !block.isEmpty {
            hasher.update(data: block)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
