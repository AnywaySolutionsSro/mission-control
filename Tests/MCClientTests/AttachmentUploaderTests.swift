import CryptoKit
import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCClient

/// Plays the host for an `AttachmentUploader`: each sent message goes to `respond`, whose
/// replies are fed back. Returning nil drops the request (no answer).
final class FakeUploadHost: Sendable {
    struct NotConnected: Error {}

    private let state = Mutex<(sent: [ClientMessage], uploader: AttachmentUploader?, fail: Bool)>(([], nil, false))
    let respond: @Sendable (ClientMessage) -> [ServerMessage]?

    init(fail: Bool = false, respond: @escaping @Sendable (ClientMessage) -> [ServerMessage]?) {
        self.respond = respond
        state.withLock { $0.fail = fail }
    }

    var sent: [ClientMessage] { state.withLock { $0.sent } }

    func attach(_ uploader: AttachmentUploader) {
        state.withLock { $0.uploader = uploader }
    }

    func send(_ message: ClientMessage) async throws {
        let (uploader, fail) = state.withLock { state in
            state.sent.append(message)
            return (state.uploader, state.fail)
        }
        if fail { throw NotConnected() }
        guard let replies = respond(message), let uploader else { return }
        Task {
            for reply in replies {
                await uploader.receive(reply)
            }
        }
    }

    /// A host that takes everything and stores the file at `/host/<name>`.
    static func accepting(kind: AttachmentKind = .image) -> FakeUploadHost {
        let received = Mutex<Int64>(0)
        let names = Mutex<[UUID: String]>([:])
        return FakeUploadHost { message in
            switch message {
            case .beginAttachment(let id, _, let name, _, _):
                names.withLock { $0[id] = name }
                return [.attachmentProgress(uploadId: id, receivedBytes: 0)]
            case .attachmentChunk(let id, _, let data):
                let total = received.withLock { $0 += Int64(data.count); return $0 }
                return [.attachmentProgress(uploadId: id, receivedBytes: total)]
            case .endAttachment(let id):
                let name = names.withLock { $0[id] ?? "" }
                return [.attachmentStored(AttachmentStored(uploadId: id, path: "/host/" + name, kind: kind, sizeBytes: 1))]
            default:
                return nil
            }
        }
    }
}

@Suite struct AttachmentUploaderTests {
    func uploader(_ host: FakeUploadHost, timeout: Duration = .seconds(10)) -> AttachmentUploader {
        // A clock that stands still: every chunk counts as fast, so sizes double predictably.
        let start = ContinuousClock.now
        let uploader = AttachmentUploader(timing: .init(replyTimeout: timeout, storeTimeout: timeout, now: { start }), send: host.send)
        host.attach(uploader)
        return uploader
    }

    @Test func aLargeFileGoesInOrderedChunksUnderTheLineCap() async throws {
        let host = FakeUploadHost.accepting()
        let data = Data((0..<(AttachmentLimits.chunkBytes * 2 + 100)).map { UInt8(truncatingIfNeeded: $0) })
        let shares = Mutex<[Double]>([])
        let stored = try await uploader(host).upload(data, name: "shot.png", sessionId: "s-1") { share in
            shares.withLock { $0.append(share) }
        }
        #expect(stored.path == "/host/shot.png")
        let sent = host.sent
        // 16, 32, 64, 128, 256 and 512 KiB, then the rest: chunks grow while the link is fast.
        #expect(sent.count == 9)
        guard case .beginAttachment(let id, "s-1", "shot.png", let size, let hash) = sent[0] else {
            Issue.record("expected the begin first")
            return
        }
        #expect(size == Int64(data.count))
        #expect(hash == SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        var sizes: [Int] = []
        var joined = Data()
        for (offset, message) in sent[1...7].enumerated() {
            guard case .attachmentChunk(id, let index, let chunk) = message else {
                Issue.record("expected chunk \(offset)")
                continue
            }
            #expect(index == offset)
            sizes.append(chunk.count)
            joined.append(chunk)
            #expect(try LineCodec.encode(message).count < LineCodec.maxLineBytes)
        }
        #expect(sizes == [16, 32, 64, 128, 256, 512].map { $0 * 1024 } + [data.count - 1_008 * 1024])
        #expect(joined == data)
        #expect(sent[8] == .endAttachment(uploadId: id))
        #expect(shares.withLock { $0 }.last == 1)
    }

    /// With the default timing chunks are timed on the real clock: whatever sizes that
    /// gives, every byte arrives in order and no chunk exceeds the protocol's limit.
    @Test func onTheRealClockEveryByteStillArrivesInOrder() async throws {
        let host = FakeUploadHost.accepting()
        let uploader = AttachmentUploader(send: host.send)
        host.attach(uploader)
        let data = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        _ = try await uploader.upload(data, name: "shot.png", sessionId: "s-1")
        var joined = Data()
        var indices: [Int] = []
        for message in host.sent {
            guard case .attachmentChunk(_, let index, let chunk) = message else { continue }
            indices.append(index)
            joined.append(chunk)
            #expect(chunk.count <= AttachmentLimits.chunkBytes)
        }
        #expect(joined == data)
        #expect(indices == Array(0..<indices.count))
    }

    @Test func refusalsAndOddRepliesThrow() async throws {
        func failing(_ reply: @escaping @Sendable (ClientMessage) -> ServerMessage?) async -> (any Error)? {
            let host = FakeUploadHost { message in reply(message).map { [$0] } }
            do {
                _ = try await uploader(host).upload(Data("x".utf8), name: "a.txt", sessionId: "s-1")
                return nil
            } catch {
                return error
            }
        }
        @Sendable func id(_ message: ClientMessage) -> UUID {
            switch message {
            case .beginAttachment(let id, _, _, _, _), .attachmentChunk(let id, _, _), .endAttachment(let id), .cancelAttachment(let id): id
            default: UUID()
            }
        }
        // Refused at begin.
        let refused = await failing { .attachmentError(uploadId: id($0), code: .tooLarge, message: "big") }
        #expect(refused as? AttachmentUploadError == .host(.tooLarge, "big"))
        // A progress count that does not match.
        let miscounted = await failing { .attachmentProgress(uploadId: id($0), receivedBytes: 7) }
        #expect(miscounted as? AttachmentUploadError == .protocolViolation)
        // Stored before the end.
        let early = await failing { .attachmentStored(AttachmentStored(uploadId: id($0), path: "/x", kind: .file, sizeBytes: 1)) }
        #expect(early as? AttachmentUploadError == .protocolViolation)
        // At the end: progress instead of stored, and a refusal.
        let progressAtEnd = await failing { message in
            if case .attachmentChunk = message { return .attachmentProgress(uploadId: id(message), receivedBytes: 1) }
            return .attachmentProgress(uploadId: id(message), receivedBytes: 0)
        }
        #expect(progressAtEnd as? AttachmentUploadError == .protocolViolation)
        let mismatch = await failing { message in
            switch message {
            case .beginAttachment: .attachmentProgress(uploadId: id(message), receivedBytes: 0)
            case .attachmentChunk: .attachmentProgress(uploadId: id(message), receivedBytes: 1)
            default: .attachmentError(uploadId: id(message), code: .hashMismatch, message: "damaged")
            }
        }
        #expect(mismatch as? AttachmentUploadError == .host(.hashMismatch, "damaged"))
    }

    @Test func noAnswerTimesOutAndAFailedSendIsNotConnected() async throws {
        let silent = FakeUploadHost { _ in nil }
        await #expect(throws: AttachmentUploadError.timedOut) {
            _ = try await uploader(silent, timeout: .milliseconds(20)).upload(Data("x".utf8), name: "a.txt", sessionId: "s-1")
        }
        let offline = FakeUploadHost(fail: true) { _ in nil }
        await #expect(throws: AttachmentUploadError.notConnected) {
            _ = try await uploader(offline).upload(Data("x".utf8), name: "a.txt", sessionId: "s-1")
        }
    }

    @Test func cancellingCancelsOnTheHost() async throws {
        let silent = FakeUploadHost { _ in nil }
        let uploader = uploader(silent)
        let task = Task { try await uploader.upload(Data("x".utf8), name: "a.txt", sessionId: "s-1") }
        #expect(await eventuallyTrue { silent.sent.count == 1 })
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        guard case .cancelAttachment? = silent.sent.last else {
            Issue.record("expected a cancel")
            return
        }
        // A task cancelled before it starts sends only the cancel.
        let early = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await uploader.upload(Data("x".utf8), name: "a.txt", sessionId: "s-1")
        }
        await #expect(throws: CancellationError.self) { try await early.value }
    }

    @Test func aHostPathThatIsNotOneSafeLineIsRefused() throws {
        func stored(_ path: String) -> AttachmentStored {
            AttachmentStored(uploadId: UUID(), path: path, kind: .image, sizeBytes: 1)
        }
        #expect(try AttachmentUploader.checked(stored("/a b/c.png")).path == "/a b/c.png")
        for bad in ["relative.png", "/a\nrm -rf ~", "/a\u{2028}b", "/a\u{1B}b"] {
            #expect(throws: AttachmentUploadError.protocolViolation) { try AttachmentUploader.checked(stored(bad)) }
        }
    }

    @Test func unrelatedRepliesAreIgnored() async {
        let uploader = AttachmentUploader { _ in }
        await uploader.receive(.pong(nonce: 1))
        await uploader.receive(.attachmentProgress(uploadId: UUID(), receivedBytes: 0))
    }
}

/// Polls `condition` for up to about 5 s.
func eventuallyTrue(_ condition: @Sendable () async -> Bool) async -> Bool {
    // Bounded by polls (at least a minute of sleeping), so a busy machine gets longer.
    for _ in 0..<6_000 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}
