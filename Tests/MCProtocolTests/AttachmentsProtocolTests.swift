import Foundation
import Testing
@testable import MCProtocol

/// The attachment messages travel as JSON lines under the cap, and an older peer reads
/// them as a newer peer's unknown message (the link goes on).
@Suite struct AttachmentsProtocolTests {
    static let id = UUID(uuidString: "00000000-0000-0000-0000-0000000000A7")!

    @Test func messagesRoundTrip() throws {
        let client: [ClientMessage] = [
            .beginAttachment(uploadId: Self.id, sessionId: "s-1", name: "shot.png", sizeBytes: 12, sha256: String(repeating: "a", count: 64)),
            .attachmentChunk(uploadId: Self.id, index: 0, data: Data([0, 1, 2])),
            .endAttachment(uploadId: Self.id),
            .cancelAttachment(uploadId: Self.id),
        ]
        for message in client {
            #expect(try LineCodec.decode(ClientMessage.self, from: LineCodec.encode(message)) == message)
        }
        let server: [ServerMessage] = [
            .attachmentProgress(uploadId: Self.id, receivedBytes: 3),
            .attachmentStored(AttachmentStored(uploadId: Self.id, path: "/a/b.png", kind: .image, sizeBytes: 3)),
            .attachmentError(uploadId: Self.id, code: .hashMismatch, message: "damaged"),
        ]
        for message in server {
            #expect(try LineCodec.decode(ServerMessage.self, from: LineCodec.encode(message)) == message)
        }
    }

    @Test func aFullChunkFitsOnOneLine() throws {
        let chunk = ClientMessage.attachmentChunk(uploadId: Self.id, index: 99, data: Data(repeating: 0xFF, count: AttachmentLimits.chunkBytes))
        #expect(try LineCodec.encode(chunk).count < LineCodec.maxLineBytes)
    }

    @Test func limitsByName() {
        #expect(AttachmentLimits.maxBytes(forName: "a.HEIC") == AttachmentLimits.maxImageBytes)
        #expect(AttachmentLimits.maxBytes(forName: "a.txt") == AttachmentLimits.maxFileBytes)
        #expect(AttachmentLimits.isUnsupportedName("x.PSD"))
        #expect(AttachmentLimits.fileExtension("/a/b.TIFF") == "tiff")
    }

    @Test func anUnknownAttachmentMessageIsSkippedNotFatal() throws {
        let line = Data(#"{"attachmentThumbnail":{"uploadId":"00000000-0000-0000-0000-0000000000A7"}}"#.utf8)
        #expect(try LineCodec.decodeKnown(ClientMessage.self, from: line) == nil)
    }
}
