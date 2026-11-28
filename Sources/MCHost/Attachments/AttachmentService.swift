import CryptoKit
import Foundation
import MCCore
import MCProtocol

/// Receives composer attachments and stores them where the session's agent can read them.
///
/// Security: an upload belongs to the connection that began it (another connection cannot
/// add to, finish or cancel it); chunks must come in order, each ≤ `AttachmentLimits.chunkBytes`,
/// never past the declared size; the whole file must hash to the declared SHA-256. Images
/// are decoded and re-encoded (no metadata survives); a file named as an image that does
/// not decode is refused. Files are written 0600 into `<root>/<session id>/` (0700) under a
/// name the host generates — the client's name contributes only letters, digits, `-` and `_`.
/// A session's folder goes when the session ends, and every folder after `retention`.
public actor AttachmentService {
    public struct Configuration: Sendable {
        /// `<host root>/attachments`; created 0700.
        public var root: URL
        public var clock: @Sendable () -> Date
        /// Folders older than this are swept.
        public var retention: TimeInterval = 7 * 24 * 60 * 60
        /// How often `sweepIfDue` sweeps.
        public var sweepInterval: TimeInterval = 60 * 60
        /// Uploads in progress at once, across connections.
        public var maxUploads = 16
        /// Uploads one connection may have in progress at once.
        public var maxUploadsPerClient = 4
        /// What one session's folder may hold (files, bytes) before uploads are refused.
        public var maxFilesPerSession = 200
        public var maxBytesPerSession: Int64 = 1024 * 1024 * 1024
        /// An unfinished upload is dropped after this long.
        public var uploadLifetime: TimeInterval = 10 * 60
        var formats = AttachmentImage.Formats()
        /// Decodes and re-encodes (`AttachmentImage.classify`); replaced in tests.
        var convert: @Sendable (Data, String, AttachmentImage.Formats) -> AttachmentImage.Verdict = {
            AttachmentImage.classify($0, name: $1, formats: $2)
        }
        /// Where finished uploads are read, converted and written: one queue of its own, never
        /// this actor, so a slow image holds up no other upload.
        var conversions = BlockingReads(
            label: "MCHost.attachment-conversions", timeout: AttachmentService.conversionTimeout,
            maxWaiting: AttachmentService.maxConversionsWaiting)

        public init(root: URL, clock: @escaping @Sendable () -> Date) {
            self.root = root
            self.clock = clock
        }
    }

    struct Upload {
        let client: UUID
        let sessionId: String
        let name: String
        let declared: Int64
        let sha256: String
        let part: URL
        let handle: FileHandle
        let startedAt: Date
        var nextIndex = 0
        var received: Int64 = 0
        var hasher = SHA256()
    }

    nonisolated let configuration: Configuration
    private var uploads: [UUID: Upload] = [:]
    private var lastSweep: Date?

    public init(_ configuration: Configuration) {
        self.configuration = configuration
    }

    var root: URL { configuration.root }
    var incoming: URL { root.appendingPathComponent(AttachmentFiles.incoming, isDirectory: true) }

    /// Where `sessionId`'s attachments are kept.
    func folder(of sessionId: String) -> URL {
        root.appendingPathComponent(sessionId, isDirectory: true)
    }

    // MARK: - Uploading

    /// Starts an upload for a known session (the engine checked it exists).
    public func begin(
        client: UUID, uploadId: UUID, sessionId: String, name: String, sizeBytes: Int64, sha256: String
    ) -> [ServerMessage] {
        if let refusal = Self.check(sessionId: sessionId, name: name, sizeBytes: sizeBytes, sha256: sha256) {
            return [.attachmentError(uploadId: uploadId, code: refusal.code, message: refusal.message)]
        }
        guard uploads[uploadId] == nil else {
            return [Self.error(uploadId, .invalid, "This upload has already started.")]
        }
        dropStaleUploads()
        guard uploads.count < configuration.maxUploads,
              uploads.values.filter({ $0.client == client }).count < configuration.maxUploadsPerClient
        else {
            return [Self.error(uploadId, .busy, "Too many uploads at once. Try again in a moment.")]
        }
        guard hasRoom(in: sessionId, for: sizeBytes) else {
            return [Self.error(uploadId, .tooLarge, "This session holds too many attachments. Start a new session.")]
        }
        do {
            try AttachmentFiles.privateDirectory(root)
            try AttachmentFiles.privateDirectory(incoming)
            let part = incoming.appendingPathComponent(uploadId.uuidString + ".part")
            let handle = try AttachmentFiles.createPart(part)
            uploads[uploadId] = Upload(
                client: client, sessionId: sessionId, name: name, declared: sizeBytes, sha256: sha256, part: part,
                handle: handle, startedAt: configuration.clock())
            return [.attachmentProgress(uploadId: uploadId, receivedBytes: 0)]
        } catch {
            return [Self.error(uploadId, .storageFailed, "The Studio couldn't store the attachment.")]
        }
    }

    /// Appends chunk `index`; any refusal drops the upload.
    public func chunk(client: UUID, uploadId: UUID, index: Int, data: Data) -> [ServerMessage] {
        guard var upload = uploads[uploadId], upload.client == client else {
            return [Self.error(uploadId, .unknownUpload, "The upload was not found. Send again.")]
        }
        let refusal: (AttachmentErrorCode, String)? =
            if index != upload.nextIndex { (.outOfOrder, "Part of the upload arrived out of order.") }
            else if data.isEmpty || data.count > AttachmentLimits.chunkBytes { (.invalid, "Part of the upload was malformed.") }
            else if upload.received + Int64(data.count) > upload.declared { (.tooLarge, "The attachment is larger than announced.") }
            else { nil }
        if let refusal {
            discard(uploadId)
            return [Self.error(uploadId, refusal.0, refusal.1)]
        }
        do {
            try upload.handle.write(contentsOf: data)
        } catch {
            discard(uploadId)
            return [Self.error(uploadId, .storageFailed, "The Studio couldn't store the attachment.")]
        }
        upload.hasher.update(data: data)
        upload.received += Int64(data.count)
        upload.nextIndex += 1
        uploads[uploadId] = upload
        return [.attachmentProgress(uploadId: uploadId, receivedBytes: upload.received)]
    }

    static let conversionTimeout: Duration = .seconds(60)
    static let maxConversionsWaiting = 4
    static let busyConverting = "The Studio is busy with other attachments. Send again in a moment."

    /// Checks the upload is complete and intact, then stores it (images re-encoded). The
    /// reading, decoding and writing run on `conversions`, off this actor: the actor goes on
    /// answering other uploads meanwhile.
    public func end(client: UUID, uploadId: UUID) async -> [ServerMessage] {
        guard let upload = uploads[uploadId], upload.client == client else {
            return [Self.error(uploadId, .unknownUpload, "The upload was not found. Send again.")]
        }
        uploads[uploadId] = nil
        try? upload.handle.close()
        guard upload.received == upload.declared else {
            try? FileManager.default.removeItem(at: upload.part)
            return [Self.error(uploadId, .invalid, "The upload is incomplete.")]
        }
        let digest = upload.hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == upload.sha256 else {
            try? FileManager.default.removeItem(at: upload.part)
            return [Self.error(uploadId, .hashMismatch, "The attachment arrived damaged. Send again.")]
        }
        let job = StoreJob(
            uploadId: uploadId, part: upload.part, name: upload.name, folder: folder(of: upload.sessionId),
            formats: configuration.formats, convert: configuration.convert)
        guard let reply = await configuration.conversions.run({ job.run() }) else {
            // Too many waiting, or too slow: nothing is stored for this upload.
            try? FileManager.default.removeItem(at: upload.part)
            return [Self.error(uploadId, .busy, Self.busyConverting)]
        }
        return [reply]
    }

    /// Drops an unfinished upload of `client`'s.
    public func cancel(client: UUID, uploadId: UUID) {
        guard uploads[uploadId]?.client == client else { return }
        discard(uploadId)
    }

    /// Drops every unfinished upload of a connection that ended.
    public func disconnected(_ client: UUID) {
        for (id, upload) in uploads where upload.client == client {
            discard(id)
        }
    }

    /// The session's folder can take another file of `size` bytes.
    private func hasRoom(in sessionId: String, for size: Int64) -> Bool {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder(of: sessionId), includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let used = files.reduce(Int64(0)) { total, file in
            total + Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return files.count < configuration.maxFilesPerSession && used + size <= configuration.maxBytesPerSession
    }

    private func discard(_ uploadId: UUID) {
        if let upload = uploads.removeValue(forKey: uploadId) {
            try? upload.handle.close()
            try? FileManager.default.removeItem(at: upload.part)
        }
    }

    private func dropStaleUploads() {
        let cutoff = configuration.clock().addingTimeInterval(-configuration.uploadLifetime)
        for (id, upload) in uploads where upload.startedAt < cutoff {
            discard(id)
        }
    }

    // MARK: - Cleanup

    /// Deletes a session's attachments (its session ended) and drops its unfinished uploads.
    public func removeSession(_ sessionId: String) {
        for (id, upload) in uploads where upload.sessionId == sessionId {
            discard(id)
        }
        guard AttachmentFiles.isSafeSessionId(sessionId) else { return }
        try? FileManager.default.removeItem(at: folder(of: sessionId))
    }

    /// Sweeps when `sweepInterval` has passed since the last sweep (or there was none).
    public func sweepIfDue(keeping live: Set<String>) {
        let now = configuration.clock()
        if let lastSweep, now.timeIntervalSince(lastSweep) < configuration.sweepInterval { return }
        sweep(keeping: live)
    }

    /// Deletes folders older than `retention` and those of sessions that are gone, stale
    /// uploads, and partial files no upload owns (left by an earlier run).
    public func sweep(keeping live: Set<String>) {
        let now = configuration.clock()
        lastSweep = now
        dropStaleUploads()
        let cutoff = now.addingTimeInterval(-configuration.retention)
        for (url, modified) in AttachmentFiles.folders(in: root)
        where modified < cutoff || !live.contains(url.lastPathComponent) {
            try? FileManager.default.removeItem(at: url)
        }
        let parts = Set(uploads.values.map(\.part.lastPathComponent))
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: incoming.path)) ?? []
        for name in leftovers where !parts.contains(name) {
            try? FileManager.default.removeItem(at: incoming.appendingPathComponent(name))
        }
    }

    // MARK: - Checks

    struct Refusal: Equatable {
        let code: AttachmentErrorCode
        let message: String
    }

    /// Why a `beginAttachment` is refused before anything is written, or nil.
    static func check(sessionId: String, name: String, sizeBytes: Int64, sha256: String) -> Refusal? {
        guard AttachmentFiles.isSafeSessionId(sessionId) else {
            return Refusal(code: .unknownSession, message: "The session was not found.")
        }
        guard !name.isEmpty, name.utf8.count <= AttachmentLimits.maxNameBytes,
              !name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        else { return Refusal(code: .invalid, message: "The file name isn't valid.") }
        guard isHexDigest(sha256) else { return Refusal(code: .invalid, message: "The checksum isn't valid.") }
        guard sizeBytes > 0 else { return Refusal(code: .invalid, message: "The file is empty.") }
        guard sizeBytes <= AttachmentLimits.maxBytes(forName: name) else {
            let isImage = AttachmentLimits.isImageName(name)
            return Refusal(code: .tooLarge, message: isImage ? "Images can be at most 30 MB." : "Files can be at most 10 MB.")
        }
        guard !SensitiveNames.isSensitive(component: (name as NSString).lastPathComponent) else {
            return Refusal(code: .unsupported, message: sensitiveMessage)
        }
        guard !AttachmentLimits.isUnsupportedName(name) else {
            return Refusal(code: .unsupported, message: "This image format isn't supported. Use PNG, JPEG, HEIC, GIF, WebP or TIFF.")
        }
        return nil
    }

    /// A name from `SensitiveNames`: the file is not handed to the agent.
    static let sensitiveMessage = "This file may hold secrets, so it isn't sent."

    static func isHexDigest(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy {
            (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0)
        }
    }

    static func error(_ uploadId: UUID, _ code: AttachmentErrorCode, _ message: String) -> ServerMessage {
        .attachmentError(uploadId: uploadId, code: code, message: message)
    }

    // MARK: - Test hooks

    var uploadCount: Int { uploads.count }

    /// Closes an upload's partial file, so the next write fails.
    func breakUpload(_ uploadId: UUID) {
        try? uploads[uploadId]?.handle.close()
    }
}
