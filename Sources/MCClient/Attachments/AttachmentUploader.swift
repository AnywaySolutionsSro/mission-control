import CryptoKit
import Foundation
import MCProtocol

public enum AttachmentUploadError: Error, Equatable, Sendable {
    case host(AttachmentErrorCode, String)
    /// No answer in time (the connection may have dropped, or the host predates uploads).
    case timedOut
    case notConnected
    /// The host answered with something that does not fit the request.
    case protocolViolation
}

/// Uploads one attachment to the host over the control connection: `beginAttachment`, then
/// each chunk in order, then `endAttachment`, waiting for the host's answer to each step.
/// Chunks are at most `AttachmentLimits.chunkBytes` and sized to the link (`ChunkPacer`).
/// The host checks the SHA-256 sent first against what it received. Cancelling the calling
/// task cancels the upload on the host.
public actor AttachmentUploader {
    public typealias Send = @Sendable (ClientMessage) async throws -> Void

    public struct Timing: Sendable {
        public var replyTimeout: Duration
        /// Re-encoding a large image takes a moment.
        public var storeTimeout: Duration
        /// Times each chunk, to size the next one (`ChunkPacer`).
        public var now: @Sendable () -> ContinuousClock.Instant

        public init(
            replyTimeout: Duration = .seconds(30), storeTimeout: Duration = .seconds(120),
            now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
        ) {
            self.replyTimeout = replyTimeout
            self.storeTimeout = storeTimeout
            self.now = now
        }
    }

    enum Reply: Sendable {
        case progress(Int64)
        case stored(AttachmentStored)
        case failure(AttachmentErrorCode, String)
    }

    private struct Waiter {
        let token: UUID
        let continuation: CheckedContinuation<Reply, any Error>
        let timer: Task<Void, Never>
    }

    private let send: Send
    private let timing: Timing
    private var waiters: [UUID: Waiter] = [:]

    public init(timing: Timing = Timing(), send: @escaping Send) {
        self.timing = timing
        self.send = send
    }

    /// Feeds a host message to the upload waiting for it; others are ignored.
    public func receive(_ message: ServerMessage) {
        switch message {
        case .attachmentProgress(let id, let received):
            resolve(id, with: .success(.progress(received)))
        case .attachmentStored(let stored):
            resolve(stored.uploadId, with: .success(.stored(stored)))
        case .attachmentError(let id, let code, let text):
            resolve(id, with: .success(.failure(code, text)))
        default:
            return
        }
    }

    /// Uploads `data` as `name` into `sessionId`'s folder and returns what the host stored.
    /// `progress` gets the share the host has received, 0…1.
    public func upload(
        _ data: Data, name: String, sessionId: String, progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> AttachmentStored {
        let id = UUID()
        let total = Int64(data.count)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        do {
            try Self.expect(
                await request(.beginAttachment(uploadId: id, sessionId: sessionId, name: name, sizeBytes: total, sha256: digest), id: id),
                received: 0)
            // Each chunk is as large as the link has been taking in good time (`ChunkPacer`).
            var pacer = ChunkPacer(maximumBytes: AttachmentLimits.chunkBytes)
            var (index, start) = (0, 0)
            while start < data.count {
                let end = min(start + pacer.bytes, data.count)
                let sent = timing.now()
                let reply = try await request(.attachmentChunk(uploadId: id, index: index, data: data.subdata(in: start..<end)), id: id)
                try Self.expect(reply, received: Int64(end))
                pacer.record(bytes: end - start, took: timing.now() - sent)
                progress(Double(end) / Double(max(total, 1)))
                (index, start) = (index + 1, end)
            }
            return try Self.checked(Self.stored(await request(.endAttachment(uploadId: id), id: id, timeout: timing.storeTimeout)))
        } catch {
            // Whatever went wrong, the host can drop its partial file now.
            try? await send(.cancelAttachment(uploadId: id))
            throw error
        }
    }

    private static func expect(_ reply: Reply, received: Int64) throws {
        switch reply {
        case .progress(let count) where count == received: return
        case .failure(let code, let text): throw AttachmentUploadError.host(code, text)
        default: throw AttachmentUploadError.protocolViolation
        }
    }

    /// The path is typed into the session on its own line: it must be absolute, one line,
    /// without control characters.
    static func checked(_ stored: AttachmentStored) throws -> AttachmentStored {
        let isSafe = stored.path.hasPrefix("/")
            && !stored.path.unicodeScalars.contains { $0.properties.generalCategory == .control || $0 == "\u{2028}" || $0 == "\u{2029}" }
        guard isSafe else { throw AttachmentUploadError.protocolViolation }
        return stored
    }

    private static func stored(_ reply: Reply) throws -> AttachmentStored {
        switch reply {
        case .stored(let stored): return stored
        case .failure(let code, let text): throw AttachmentUploadError.host(code, text)
        case .progress: throw AttachmentUploadError.protocolViolation
        }
    }

    private func resolve(_ id: UUID, token: UUID? = nil, with result: Result<Reply, any Error>) {
        guard let waiter = waiters[id], token == nil || token == waiter.token else { return }
        waiters[id] = nil
        waiter.timer.cancel()
        waiter.continuation.resume(with: result)
    }

    /// Sends `message` and waits for the upload's next reply, at most `timeout`.
    private func request(_ message: ClientMessage, id: UUID, timeout: Duration? = nil) async throws -> Reply {
        try Task.checkCancellation()
        let token = UUID()
        let send = send
        let limit = timeout ?? timing.replyTimeout
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timer = Task {
                    try? await Task.sleep(for: limit)
                    self.resolve(id, token: token, with: .failure(AttachmentUploadError.timedOut))
                }
                waiters[id] = Waiter(token: token, continuation: continuation, timer: timer)
                Task {
                    do {
                        try await send(message)
                    } catch {
                        self.resolve(id, token: token, with: .failure(AttachmentUploadError.notConnected))
                    }
                }
            }
        } onCancel: {
            Task { await self.resolve(id, token: token, with: .failure(CancellationError())) }
        }
    }
}
