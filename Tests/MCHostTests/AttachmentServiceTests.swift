import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import MCProtocol
import Testing
import UniformTypeIdentifiers
@testable import MCHost

/// Test images, encoded with ImageIO (with metadata the host must strip).
enum ImageFixtures {
    static func image(width: Int = 40, height: Int = 30) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    /// `image` as `type`, carrying GPS and EXIF metadata.
    static func encoded(_ type: UTType, width: Int = 40, height: Int = 30) -> Data {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
        let metadata: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 50.08, kCGImagePropertyGPSLongitude: 14.42],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "secret place"],
        ]
        CGImageDestinationAddImage(destination, image(width: width, height: height), metadata as CFDictionary)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    /// A real PNG whose header is changed to claim `width` × `height` (its pixels no longer fit).
    static func pngHeader(width: UInt32, height: UInt32) -> Data {
        var bytes = [UInt8](encoded(.png))
        // Signature (8), length (4), "IHDR" (4), then width and height; the CRC follows the 13 data bytes.
        bytes.replaceSubrange(16..<20, with: withUnsafeBytes(of: width.bigEndian, Array.init))
        bytes.replaceSubrange(20..<24, with: withUnsafeBytes(of: height.bigEndian, Array.init))
        let crc = Data(bytes[12..<29]).crc32
        bytes.replaceSubrange(29..<33, with: withUnsafeBytes(of: crc.bigEndian, Array.init))
        return Data(bytes)
    }

    static func properties(of data: Data) -> [CFString: Any] {
        let source = CGImageSourceCreateWithData(data as CFData, nil)!
        return CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
    }

    static func type(of data: Data) -> String? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceGetType($0) as String? }
    }
}

extension Data {
    /// The PNG chunk CRC (CRC-32, IEEE).
    var crc32: UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in self {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        return crc ^ 0xFFFF_FFFF
    }

    var sha256Hex: String { SHA256.hash(data: self).map { String(format: "%02x", $0) }.joined() }
}

/// A service on a temporary root with a settable clock.
struct AttachmentRig {
    let base: URL
    let clock = TestDate()
    let service: AttachmentService
    let client = UUID()

    init(maxUploads: Int = 16, maxFilesPerSession: Int = 200, formats: AttachmentImage.Formats = .init()) {
        base = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-att-" + UUID().uuidString.prefix(8))
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let clock = clock
        var configuration = AttachmentService.Configuration(root: base.appendingPathComponent("attachments"), clock: { clock.now })
        configuration.maxUploads = maxUploads
        configuration.maxFilesPerSession = maxFilesPerSession
        configuration.formats = formats
        service = AttachmentService(configuration)
    }

    var root: URL { base.appendingPathComponent("attachments") }

    var incomingIsEmpty: Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(".incoming").path).isEmpty) == true
    }

    func cleanup() { try? FileManager.default.removeItem(at: base) }

    /// Uploads `data` in chunks of `chunk` bytes and returns every reply.
    func upload(
        _ data: Data, name: String, session: String = "s-1", id: UUID = UUID(), chunk: Int = AttachmentLimits.chunkBytes
    ) async -> [ServerMessage] {
        var replies = await service.begin(
            client: client, uploadId: id, sessionId: session, name: name, sizeBytes: Int64(data.count), sha256: data.sha256Hex)
        var offset = 0
        var index = 0
        while offset < data.count {
            let end = Swift.min(offset + chunk, data.count)
            replies += await service.chunk(client: client, uploadId: id, index: index, data: data.subdata(in: offset..<end))
            offset = end
            index += 1
        }
        replies += await service.end(client: client, uploadId: id)
        return replies
    }

    func stored(_ replies: [ServerMessage]) -> AttachmentStored? {
        for reply in replies {
            if case .attachmentStored(let stored) = reply { return stored }
        }
        return nil
    }

    func error(_ replies: [ServerMessage]) -> AttachmentErrorCode? {
        for reply in replies {
            if case .attachmentError(_, let code, _) = reply { return code }
        }
        return nil
    }
}

func withRig(maxUploads: Int = 16, formats: AttachmentImage.Formats = .init(), _ body: (AttachmentRig) async throws -> Void) async throws {
    let rig = AttachmentRig(maxUploads: maxUploads, formats: formats)
    defer { rig.cleanup() }
    try await body(rig)
}

func mode(of path: String) -> mode_t {
    var info = stat()
    lstat(path, &info)
    return info.st_mode & 0o777
}

@Suite struct AttachmentServiceTests {
    @Test func aScreenshotIsReencodedWithoutMetadataIntoThePrivateSessionFolder() async throws {
        try await withRig { rig in
            let png = ImageFixtures.encoded(.png)
            // Several chunks, so order and progress are exercised.
            let replies = await rig.upload(png, name: "../../Screenshot 2026-11-28 at 10.00.00.png", chunk: 100)
            #expect(replies.first == .attachmentProgress(uploadId: replies.uploadId!, receivedBytes: 0))
            let stored = try #require(rig.stored(replies))
            #expect(stored.kind == .image)
            let url = URL(fileURLWithPath: stored.path)
            #expect(url.deletingLastPathComponent().path == rig.root.appendingPathComponent("s-1").path)
            #expect(url.lastPathComponent.hasPrefix("Screenshot2026-11-28at100000-"))
            #expect(url.pathExtension == "png")
            #expect(mode(of: stored.path) == 0o600)
            #expect(mode(of: url.deletingLastPathComponent().path) == 0o700)
            #expect(mode(of: rig.root.path) == 0o700)
            let written = try Data(contentsOf: url)
            #expect(Int64(written.count) == stored.sizeBytes)
            #expect(ImageFixtures.type(of: written) == UTType.png.identifier)
            let properties = ImageFixtures.properties(of: written)
            #expect(properties[kCGImagePropertyGPSDictionary] == nil)
            let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
            #expect(exif?[kCGImagePropertyExifUserComment] == nil)
            #expect(properties[kCGImagePropertyPixelWidth] as? Int == 40)
            #expect(await rig.service.uploadCount == 0)
            // No partial file is left behind.
            #expect(rig.incomingIsEmpty)
        }
    }

    @Test(arguments: [
        (UTType.jpeg, "photo.jpg", "jpg"), (UTType.heic, "photo.HEIC", "jpg"), (UTType.gif, "anim.gif", "png"),
        (UTType.tiff, "scan.tiff", "png"),
    ])
    func everyAcceptedFormatIsReencoded(type: UTType, name: String, ext: String) async throws {
        try await withRig { rig in
            let stored = try #require(await rig.stored(rig.upload(ImageFixtures.encoded(type), name: name)))
            #expect(stored.kind == .image)
            #expect(URL(fileURLWithPath: stored.path).pathExtension == ext)
            let written = try Data(contentsOf: URL(fileURLWithPath: stored.path))
            #expect(ImageFixtures.properties(of: written)[kCGImagePropertyGPSDictionary] == nil)
        }
    }

    @Test func largeImagesAreShrunk() async throws {
        try await withRig { rig in
            let big = ImageFixtures.encoded(.png, width: 5000, height: 100)
            let stored = try #require(await rig.stored(rig.upload(big, name: "wide.png")))
            let written = try Data(contentsOf: URL(fileURLWithPath: stored.path))
            #expect(ImageFixtures.properties(of: written)[kCGImagePropertyPixelWidth] as? Int == AttachmentImage.maxEdge)
        }
    }

    @Test func aPlainFileIsStoredAsItIsUnderAGeneratedName() async throws {
        try await withRig { rig in
            let text = Data("hello, Claude\n".utf8)
            let stored = try #require(await rig.stored(rig.upload(text, name: "/Users/me/secret dir/notes.v2.TXT")))
            #expect(stored.kind == .file)
            let url = URL(fileURLWithPath: stored.path)
            #expect(url.lastPathComponent.hasPrefix("notesv2-"))
            #expect(url.pathExtension == "txt")
            #expect(try Data(contentsOf: url) == text)
            #expect(mode(of: url.path) == 0o600)
        }
    }

    @Test func refusals() async throws {
        try await withRig { rig in
            // Named as an image, but not one.
            #expect(await rig.error(rig.upload(Data("not a png".utf8), name: "fake.png")) == .notDecodable)
            // A format the host does not take.
            #expect(await rig.error(rig.upload(ImageFixtures.encoded(.bmp), name: "old.bmp")) == .unsupported)
            // An accepted signature that does not decode.
            #expect(await rig.error(rig.upload(Data(ImageFixtures.pngHeader(width: 10, height: 10).prefix(8)), name: "x.png")) == .notDecodable)
            let png = ImageFixtures.encoded(.png)
            var corrupt = [UInt8](png)
            corrupt.replaceSubrange(41..<60, with: [UInt8](repeating: 0xFF, count: 19))
            for broken in [png.prefix(png.count / 2), Data(corrupt), ImageFixtures.encoded(.jpeg).prefix(200)] {
                #expect(await rig.error(rig.upload(Data(broken), name: "y.png")) == .notDecodable)
            }
            // A header that claims more pixels than the data holds does not decode.
            #expect(await rig.error(rig.upload(ImageFixtures.pngHeader(width: 60_000, height: 60_000), name: "bomb.png")) == .notDecodable)
            // An image detected by content but named otherwise is still re-encoded.
            #expect(await rig.stored(rig.upload(ImageFixtures.encoded(.png), name: "image.dat"))?.kind == .image)
            #expect(rig.incomingIsEmpty)
        }
    }

    @Test func tooManyPixelsAreRefusedBeforeDecoding() async throws {
        try await withRig(formats: .init(maxPixels: 100)) { rig in
            #expect(await rig.error(rig.upload(ImageFixtures.encoded(.png), name: "a.png")) == .tooLarge)
        }
    }

    @Test func aReencodedImageLargerThanTheCapIsRefused() async throws {
        try await withRig(formats: .init(maxOutputBytes: 10)) { rig in
            #expect(await rig.error(rig.upload(ImageFixtures.encoded(.png), name: "a.png")) == .tooLarge)
        }
    }

    @Test func perConnectionAndPerSessionCaps() async throws {
        try await withRig { rig in
            let data = Data("x".utf8)
            for _ in 0..<4 {
                _ = await rig.service.begin(client: rig.client, uploadId: UUID(), sessionId: "s-1", name: "a.txt", sizeBytes: 1, sha256: data.sha256Hex)
            }
            #expect(await rig.error(rig.service.begin(client: rig.client, uploadId: UUID(), sessionId: "s-1", name: "a.txt", sizeBytes: 1, sha256: data.sha256Hex)) == .busy)
            // Another connection still gets a slot.
            #expect(await rig.error(rig.service.begin(client: UUID(), uploadId: UUID(), sessionId: "s-1", name: "a.txt", sizeBytes: 1, sha256: data.sha256Hex)) == nil)
            await rig.service.disconnected(rig.client)
        }
        var capped = AttachmentRig()
        defer { capped.cleanup() }
        capped = AttachmentRig(maxFilesPerSession: 2)
        let data = Data("x".utf8)
        _ = await capped.upload(data, name: "a.txt")
        // A folder inside the session folder counts as a file of no size.
        try FileManager.default.createDirectory(at: capped.root.appendingPathComponent("s-1/sub"), withIntermediateDirectories: true)
        #expect(await capped.error(capped.upload(data, name: "b.txt")) == .tooLarge)
        // Another session has its own room.
        #expect(await capped.error(capped.upload(data, name: "b.txt", session: "s-2")) == nil)
        capped.cleanup()
    }

    @Test func anImageThatCannotBeReencodedIsRefused() async throws {
        try await withRig(formats: .init(photo: .plainText, other: .plainText)) { rig in
            #expect(await rig.error(rig.upload(ImageFixtures.encoded(.png), name: "a.png")) == .notDecodable)
        }
    }

    @Test func sizeCaps() async throws {
        try await withRig { rig in
            let hash = Data().sha256Hex
            func begin(_ name: String, _ size: Int64) async -> AttachmentErrorCode? {
                await rig.error(rig.service.begin(client: rig.client, uploadId: UUID(), sessionId: "s-1", name: name, sizeBytes: size, sha256: hash))
            }
            #expect(await begin("big.png", AttachmentLimits.maxImageBytes + 1) == .tooLarge)
            #expect(await begin("big.zip", AttachmentLimits.maxFileBytes + 1) == .tooLarge)
            #expect(await begin("empty.txt", 0) == .invalid)
            // An image may be larger than a file.
            #expect(await begin("big.png", AttachmentLimits.maxFileBytes + 1) == nil)
        }
    }

    @Test func malformedBeginsAreRefused() async throws {
        let hash = Data("x".utf8).sha256Hex
        #expect(AttachmentService.check(sessionId: "../s-2", name: "a.txt", sizeBytes: 1, sha256: hash)?.code == .unknownSession)
        #expect(AttachmentService.check(sessionId: "", name: "a.txt", sizeBytes: 1, sha256: hash)?.code == .unknownSession)
        #expect(AttachmentService.check(sessionId: "s-1", name: "", sizeBytes: 1, sha256: hash)?.code == .invalid)
        #expect(AttachmentService.check(sessionId: "s-1", name: "a\u{0}b", sizeBytes: 1, sha256: hash)?.code == .invalid)
        #expect(AttachmentService.check(sessionId: "s-1", name: String(repeating: "a", count: 256), sizeBytes: 1, sha256: hash)?.code == .invalid)
        #expect(AttachmentService.check(sessionId: "s-1", name: "a.txt", sizeBytes: 1, sha256: "XYZ")?.code == .invalid)
        #expect(AttachmentService.check(sessionId: "s-1", name: "a.txt", sizeBytes: 1, sha256: hash.uppercased())?.code == .invalid)
        #expect(AttachmentService.check(sessionId: "s-1", name: "a.psd", sizeBytes: 1, sha256: hash)?.code == .unsupported)
        #expect(AttachmentService.check(sessionId: "s-1", name: "a.txt", sizeBytes: 1, sha256: hash) == nil)
        try await withRig { rig in
            let replies = await rig.service.begin(client: rig.client, uploadId: UUID(), sessionId: "a/b", name: "a.txt", sizeBytes: 1, sha256: hash)
            #expect(rig.error(replies) == .unknownSession)
        }
    }

    @Test func chunkRefusalsDropTheUpload() async throws {
        try await withRig { rig in
            let data = Data(repeating: 9, count: 10)
            func started() async -> UUID {
                let id = UUID()
                _ = await rig.service.begin(client: rig.client, uploadId: id, sessionId: "s-1", name: "a.txt", sizeBytes: 10, sha256: data.sha256Hex)
                return id
            }
            // Out of order.
            var id = await started()
            #expect(await rig.error(rig.service.chunk(client: rig.client, uploadId: id, index: 1, data: data)) == .outOfOrder)
            #expect(await rig.error(rig.service.end(client: rig.client, uploadId: id)) == .unknownUpload)
            // Empty and oversized chunks.
            id = await started()
            #expect(await rig.error(rig.service.chunk(client: rig.client, uploadId: id, index: 0, data: Data())) == .invalid)
            id = await started()
            let huge = Data(repeating: 0, count: AttachmentLimits.chunkBytes + 1)
            #expect(await rig.error(rig.service.chunk(client: rig.client, uploadId: id, index: 0, data: huge)) == .invalid)
            // More than declared.
            id = await started()
            #expect(await rig.error(rig.service.chunk(client: rig.client, uploadId: id, index: 0, data: data + data)) == .tooLarge)
            // Another connection's upload is not found.
            id = await started()
            #expect(await rig.error(rig.service.chunk(client: UUID(), uploadId: id, index: 0, data: data)) == .unknownUpload)
            #expect(await rig.error(rig.service.end(client: UUID(), uploadId: id)) == .unknownUpload)
            await rig.service.cancel(client: UUID(), uploadId: id)
            #expect(await rig.service.uploadCount == 1)
            await rig.service.cancel(client: rig.client, uploadId: id)
            #expect(await rig.service.uploadCount == 0)
            #expect(rig.incomingIsEmpty)
        }
    }

    @Test func endRefusals() async throws {
        try await withRig { rig in
            let data = Data(repeating: 9, count: 10)
            // Incomplete.
            var id = UUID()
            _ = await rig.service.begin(client: rig.client, uploadId: id, sessionId: "s-1", name: "a.txt", sizeBytes: 20, sha256: data.sha256Hex)
            _ = await rig.service.chunk(client: rig.client, uploadId: id, index: 0, data: data)
            #expect(await rig.error(rig.service.end(client: rig.client, uploadId: id)) == .invalid)
            // Hash mismatch.
            id = UUID()
            _ = await rig.service.begin(client: rig.client, uploadId: id, sessionId: "s-1", name: "a.txt", sizeBytes: 10, sha256: Data("other".utf8).sha256Hex)
            _ = await rig.service.chunk(client: rig.client, uploadId: id, index: 0, data: data)
            #expect(await rig.error(rig.service.end(client: rig.client, uploadId: id)) == .hashMismatch)
            #expect(!FileManager.default.fileExists(atPath: rig.root.appendingPathComponent("s-1").path))
            // The same upload id twice.
            id = UUID()
            _ = await rig.service.begin(client: rig.client, uploadId: id, sessionId: "s-1", name: "a.txt", sizeBytes: 10, sha256: data.sha256Hex)
            #expect(await rig.error(rig.service.begin(client: rig.client, uploadId: id, sessionId: "s-1", name: "a.txt", sizeBytes: 10, sha256: data.sha256Hex)) == .invalid)
        }
    }

    @Test func storageFailures() async throws {
        try await withRig { rig in
            let data = Data(repeating: 9, count: 10)
            // The root cannot be made: something else is in the way.
            try Data().write(to: rig.root)
            #expect(await rig.error(rig.upload(data, name: "a.txt")) == .storageFailed)
            try FileManager.default.removeItem(at: rig.root)
            // A write that fails.
            var id = UUID()
            _ = await rig.service.begin(client: rig.client, uploadId: id, sessionId: "s-1", name: "a.txt", sizeBytes: 10, sha256: data.sha256Hex)
            await rig.service.breakUpload(id)
            #expect(await rig.error(rig.service.chunk(client: rig.client, uploadId: id, index: 0, data: data)) == .storageFailed)
            // The partial file vanished.
            id = UUID()
            _ = await rig.service.begin(client: rig.client, uploadId: id, sessionId: "s-1", name: "a.txt", sizeBytes: 10, sha256: data.sha256Hex)
            _ = await rig.service.chunk(client: rig.client, uploadId: id, index: 0, data: data)
            try FileManager.default.removeItem(at: rig.root.appendingPathComponent(".incoming/\(id.uuidString).part"))
            #expect(await rig.error(rig.service.end(client: rig.client, uploadId: id)) == .storageFailed)
            // A partial file of that name is already there.
            id = UUID()
            try Data().write(to: rig.root.appendingPathComponent(".incoming/\(id.uuidString).part"))
            #expect(await rig.error(rig.service.begin(client: rig.client, uploadId: id, sessionId: "s-1", name: "a.txt", sizeBytes: 10, sha256: data.sha256Hex)) == .storageFailed)
            // The session folder is not a private directory.
            try Data().write(to: rig.root.appendingPathComponent("s-1"))
            #expect(await rig.error(rig.upload(data, name: "a.txt")) == .storageFailed)
        }
    }

    @Test func busyAndStaleUploads() async throws {
        try await withRig(maxUploads: 1) { rig in
            let hash = Data("x".utf8).sha256Hex
            let first = UUID()
            _ = await rig.service.begin(client: rig.client, uploadId: first, sessionId: "s-1", name: "a.txt", sizeBytes: 1, sha256: hash)
            #expect(await rig.error(rig.service.begin(client: rig.client, uploadId: UUID(), sessionId: "s-1", name: "a.txt", sizeBytes: 1, sha256: hash)) == .busy)
            // After its lifetime the first is dropped, and room is made.
            rig.clock.advance(by: rig.service.configuration.uploadLifetime + 1)
            #expect(await rig.error(rig.service.begin(client: rig.client, uploadId: UUID(), sessionId: "s-1", name: "a.txt", sizeBytes: 1, sha256: hash)) == nil)
            #expect(await rig.error(rig.service.chunk(client: rig.client, uploadId: first, index: 0, data: Data("x".utf8))) == .unknownUpload)
        }
    }

    @Test func aDisconnectDropsThatConnectionsUploadsOnly() async throws {
        try await withRig { rig in
            let hash = Data("x".utf8).sha256Hex
            let other = UUID()
            _ = await rig.service.begin(client: rig.client, uploadId: UUID(), sessionId: "s-1", name: "a.txt", sizeBytes: 1, sha256: hash)
            _ = await rig.service.begin(client: other, uploadId: UUID(), sessionId: "s-1", name: "a.txt", sizeBytes: 1, sha256: hash)
            await rig.service.disconnected(rig.client)
            #expect(await rig.service.uploadCount == 1)
        }
    }

    @Test func removingASessionDeletesItsFolderAndUploads() async throws {
        try await withRig { rig in
            let data = Data("x".utf8)
            _ = try #require(await rig.stored(rig.upload(data, name: "a.txt", session: "s-1")))
            let kept = try #require(await rig.stored(rig.upload(data, name: "a.txt", session: "s-2")))
            _ = await rig.service.begin(client: rig.client, uploadId: UUID(), sessionId: "s-1", name: "b.txt", sizeBytes: 1, sha256: data.sha256Hex)
            await rig.service.removeSession("s-1")
            await rig.service.removeSession("../s-2")
            #expect(!FileManager.default.fileExists(atPath: rig.root.appendingPathComponent("s-1").path))
            #expect(FileManager.default.fileExists(atPath: kept.path))
            #expect(await rig.service.uploadCount == 0)
        }
    }

    @Test func theSweepDeletesOldAndOrphanedFoldersAndLeftovers() async throws {
        try await withRig { rig in
            // Nothing to sweep yet (no root).
            await rig.service.sweep(keeping: [])
            let data = Data("x".utf8)
            let old = try #require(await rig.stored(rig.upload(data, name: "a.txt", session: "s-old")))
            let fresh = try #require(await rig.stored(rig.upload(data, name: "a.txt", session: "s-new")))
            _ = try #require(await rig.stored(rig.upload(data, name: "a.txt", session: "s-gone")))
            let aWeekAgo = rig.clock.now.addingTimeInterval(-8 * 24 * 60 * 60)
            try FileManager.default.setAttributes(
                [.modificationDate: aWeekAgo], ofItemAtPath: URL(fileURLWithPath: old.path).deletingLastPathComponent().path)
            try FileManager.default.setAttributes(
                [.modificationDate: rig.clock.now], ofItemAtPath: URL(fileURLWithPath: fresh.path).deletingLastPathComponent().path)
            // A leftover partial file, a stray file and a symlink.
            let incoming = rig.root.appendingPathComponent(".incoming")
            try Data().write(to: incoming.appendingPathComponent("stale.part"))
            try Data().write(to: rig.root.appendingPathComponent("stray"))
            try FileManager.default.createSymbolicLink(at: rig.root.appendingPathComponent("s-link"), withDestinationURL: rig.base)
            let active = UUID()
            _ = await rig.service.begin(client: rig.client, uploadId: active, sessionId: "s-new", name: "b.txt", sizeBytes: 1, sha256: data.sha256Hex)

            await rig.service.sweep(keeping: ["s-old", "s-new"])

            #expect(!FileManager.default.fileExists(atPath: old.path))
            #expect(FileManager.default.fileExists(atPath: fresh.path))
            #expect(!FileManager.default.fileExists(atPath: rig.root.appendingPathComponent("s-gone").path))
            #expect(!FileManager.default.fileExists(atPath: incoming.appendingPathComponent("stale.part").path))
            #expect(FileManager.default.fileExists(atPath: incoming.appendingPathComponent(active.uuidString + ".part").path))
            #expect(FileManager.default.fileExists(atPath: rig.base.path))
            // Not again until the interval has passed.
            try FileManager.default.removeItem(at: URL(fileURLWithPath: fresh.path).deletingLastPathComponent())
            _ = try #require(await rig.stored(rig.upload(data, name: "a.txt", session: "s-gone")))
            await rig.service.sweepIfDue(keeping: [])
            #expect(FileManager.default.fileExists(atPath: rig.root.appendingPathComponent("s-gone").path))
            rig.clock.advance(by: rig.service.configuration.sweepInterval)
            await rig.service.sweepIfDue(keeping: [])
            #expect(!FileManager.default.fileExists(atPath: rig.root.appendingPathComponent("s-gone").path))
        }
    }

    @Test func storedNamesAreGeneratedAndSafe() {
        let name = AttachmentFiles.storedName(for: "../../etc/pass wd.sh;rm -rf ~")
        #expect(!name.contains("/") && !name.contains(" ") && !name.contains(";") && !name.hasPrefix("."))
        #expect(AttachmentFiles.storedName(for: "....").hasPrefix("attachment-"))
        #expect(!AttachmentFiles.storedName(for: "noext").contains("."))
        #expect(AttachmentFiles.storedName(for: "a.png", ext: "jpg").hasSuffix(".jpg"))
        #expect(AttachmentFiles.storedName(for: String(repeating: "x", count: 300) + ".txt").count < 60)
        #expect(AttachmentFiles.isSafeSessionId("0D1E-ab"))
        #expect(!AttachmentFiles.isSafeSessionId(".."))
        #expect(!AttachmentFiles.isSafeSessionId(String(repeating: "a", count: 129)))
        #expect(throws: (any Error).self) {
            try AttachmentFiles.writeNew(Data(), to: URL(fileURLWithPath: "/nonexistent-\(UUID())/x"))
        }
        #expect(AttachmentImage.encode(ImageFixtures.image(), as: .plainText, properties: [:]) == nil)
    }

    @Test func protocolTypesDecodeLeniently() throws {
        let kind = try JSONDecoder().decode([AttachmentKind].self, from: Data(#"["image","video"]"#.utf8))
        #expect(kind == [.image, .file])
        let code = try JSONDecoder().decode([AttachmentErrorCode].self, from: Data(#"["busy","later"]"#.utf8))
        #expect(code == [.busy, .invalid])
        #expect(AttachmentPrompt.text("  Look  ", paths: ["/a.png", "/b.txt"]) == "Look\n\n/a.png\n/b.txt")
        #expect(AttachmentPrompt.text(" ", paths: ["/a.png"]) == "/a.png")
        #expect(AttachmentPrompt.text("Plain", paths: []) == "Plain")
    }
}

extension Array where Element == ServerMessage {
    var uploadId: UUID? {
        for message in self {
            if case .attachmentProgress(let id, _) = message { return id }
        }
        return nil
    }
}
