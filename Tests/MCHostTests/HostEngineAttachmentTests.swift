import Foundation
import MCProtocol
import MCSocket
import Testing
@testable import MCHost

/// The engine checks the session and the connection, and ties attachments to the session's
/// life: deleted when it ends, swept at start and while maintaining.
@Suite struct HostEngineAttachmentTests {
    static let data = Data("look at this\n".utf8)

    static func begin(_ id: UUID, session: String = "s-1") -> ClientMessage {
        .beginAttachment(uploadId: id, sessionId: session, name: "note.txt", sizeBytes: Int64(data.count), sha256: data.sha256Hex)
    }

    @Test func anUploadThroughTheControlConnectionIsStoredUnderTheHostRoot() async throws {
        try await withHarness { h in
            try h.addSession()
            let control = try ControlServer(engine: h.engine, path: h.paths.controlSocket.path)
            try control.start()
            defer { control.stop() }
            let connection = try await UnixSocketClient.connect(path: h.paths.controlSocket.path)
            let id = UUID()
            try await send(Self.begin(id), on: connection)
            #expect(try await readMessage(ServerMessage.self, from: connection) == .attachmentProgress(uploadId: id, receivedBytes: 0))
            try await send(ClientMessage.attachmentChunk(uploadId: id, index: 0, data: Self.data), on: connection)
            #expect(try await readMessage(ServerMessage.self, from: connection)
                == .attachmentProgress(uploadId: id, receivedBytes: Int64(Self.data.count)))
            try await send(ClientMessage.endAttachment(uploadId: id), on: connection)
            guard case .attachmentStored(let stored)? = try await readMessage(ServerMessage.self, from: connection) else {
                Issue.record("expected the stored attachment")
                return
            }
            #expect(stored.path.hasPrefix(h.paths.root.appendingPathComponent("attachments/s-1/").path))
            #expect(try Data(contentsOf: URL(fileURLWithPath: stored.path)) == Self.data)
            // An upload left unfinished goes with its connection.
            let open = UUID()
            try await send(Self.begin(open), on: connection)
            _ = try await readMessage(ServerMessage.self, from: connection)
            try await send(ClientMessage.cancelAttachment(uploadId: UUID()), on: connection)
            await connection.close()
            let service = await h.engine.attachmentService
            #expect(await eventually { await service.uploadCount == 0 })
        }
    }

    @Test func anUnknownSessionIsRefusedAndOtherMessagesAreNotAttachments() async throws {
        try await withHarness { h in
            let id = UUID()
            #expect(await h.engine.handle(Self.begin(id, session: "s-9"))
                == [.attachmentError(uploadId: id, code: .unknownSession, message: "The session was not found.")])
            #expect(await h.engine.handle(Self.begin(id, session: "../s-1")).first.map(Self.code) == .unknownSession)
            #expect(await h.engine.attachmentReplies(.listProjects, client: UUID()).isEmpty)
            // Without a connection, messages share one client.
            try h.addSession()
            #expect(await h.engine.handle(Self.begin(id)) == [.attachmentProgress(uploadId: id, receivedBytes: 0)])
            #expect(await h.engine.handle(.attachmentChunk(uploadId: id, index: 0, data: Self.data)).count == 1)
            #expect(await h.engine.handle(.cancelAttachment(uploadId: id)).isEmpty)
            #expect(await h.engine.handle(.endAttachment(uploadId: id)).first.map(Self.code) == .unknownUpload)
        }
    }

    @Test func endingASessionDeletesItsAttachments() async throws {
        try await withHarness { h in
            try h.addSession()
            let stored = try await Self.upload(h)
            #expect(await h.engine.handle(.retire(sessionId: "s-1")).isEmpty)
            #expect(!FileManager.default.fileExists(atPath: URL(fileURLWithPath: stored).deletingLastPathComponent().path))
        }
    }

    @Test func startAndMaintenanceSweepOrphanedFolders() async throws {
        try await withHarness { h in
            try h.addSession()
            let clock = h.clock
            let service = AttachmentService(.init(root: h.base.appendingPathComponent("att"), clock: { clock.now }))
            await h.engine.useAttachments(service)
            let stored = try await Self.upload(h)
            let folder = URL(fileURLWithPath: stored).deletingLastPathComponent()
            try FileManager.default.setAttributes([.modificationDate: clock.now], ofItemAtPath: folder.path)
            let orphan = h.base.appendingPathComponent("att/s-gone")
            try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.modificationDate: clock.now], ofItemAtPath: orphan.path)
            try await h.engine.start()
            #expect(!FileManager.default.fileExists(atPath: orphan.path))
            #expect(FileManager.default.fileExists(atPath: stored))
            // A week later, the maintenance loop sweeps the session's own folder too.
            clock.advance(by: 8 * 24 * 60 * 60)
            let engine = h.engine
            let task = Task { await engine.maintain(every: .milliseconds(5)) }
            #expect(await eventually { !FileManager.default.fileExists(atPath: stored) })
            task.cancel()
        }
    }

    @Test func aBrokenStoreSkipsTheSweep() async throws {
        try await withHarness { h in
            let orphan = h.paths.root.appendingPathComponent("attachments/s-gone")
            try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)
            try h.store.rawDatabase.execute("DROP TABLE sessions")
            await h.engine.sweepAttachmentsIfDue()
            #expect(FileManager.default.fileExists(atPath: orphan.path))
        }
    }

    static func upload(_ h: EngineHarness) async throws -> String {
        let id = UUID()
        _ = await h.engine.handle(begin(id))
        _ = await h.engine.handle(.attachmentChunk(uploadId: id, index: 0, data: data))
        guard case .attachmentStored(let stored)? = await h.engine.handle(.endAttachment(uploadId: id)).first else {
            throw CocoaError(.fileWriteUnknown)
        }
        return stored.path
    }

    static func code(_ message: ServerMessage) -> AttachmentErrorCode? {
        if case .attachmentError(_, let code, _) = message { return code }
        return nil
    }
}
