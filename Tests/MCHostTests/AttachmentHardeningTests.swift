import CoreGraphics
import Foundation
import ImageIO
import MCProtocol
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import MCHost

/// W4-SEC2: attachments that name a secret, and images built to hurt the decoder.
@Suite(.timeLimit(.minutes(2))) struct AttachmentHardeningTests {
    // MARK: Secrets

    @Test(arguments: [".env", "prod.env", "id_rsa", "id_ed25519.pub", "credentials.json", "server.pem", "/Users/me/.aws/id_ecdsa"])
    func aFileNamedLikeASecretIsNeverStored(_ name: String) async throws {
        let hash = Data("x".utf8).sha256Hex
        let refusal = try #require(AttachmentService.check(sessionId: "s-1", name: name, sizeBytes: 1, sha256: hash))
        #expect(refusal.code == .unsupported)
        #expect(refusal.message == AttachmentService.sensitiveMessage)
        try await withRig { rig in
            #expect(await rig.error(rig.upload(Data("SECRET=1".utf8), name: name)) == .unsupported)
            #expect(!FileManager.default.fileExists(atPath: rig.root.appendingPathComponent("s-1").path))
        }
    }

    // MARK: Header checks, before decoding

    /// A real PNG whose header claims a size it does not have is refused from the header
    /// alone: nothing tries to decode billions of pixels. The decodes are counted, not timed.
    @Test func aHeaderClaimingAHugeImageIsRefusedWithoutDecoding() async throws {
        let decodes = Mutex(0)
        var formats = AttachmentImage.Formats()
        formats.decode = { source, options in
            decodes.withLock { $0 += 1 }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options)
        }
        // ImageIO gives no size for a header that lies this much: unreadable, refused.
        let bombs = [(100_000, 100_000), (12_000, 12_000)].map { ImageFixtures.pngHeader(width: UInt32($0.0), height: UInt32($0.1)) }
        for bomb in bombs {
            guard case .refused(let code, _) = AttachmentImage.classify(bomb, name: "bomb.png", formats: formats) else {
                Issue.record("a lying header was not refused")
                continue
            }
            #expect([.tooLarge, .notDecodable].contains(code))
        }
        #expect(decodes.withLock { $0 } == 0)
        // The count is real: an honest image is decoded once.
        _ = AttachmentImage.classify(ImageFixtures.encoded(.png, width: 4, height: 4), name: "ok.png", formats: formats)
        #expect(decodes.withLock { $0 } == 1)
        try await withRig { rig in
            for bomb in bombs {
                #expect([.tooLarge, .notDecodable].contains(rig.error(await rig.upload(bomb, name: "bomb.png"))))
            }
            #expect(rig.incomingIsEmpty)
        }
    }

    /// The pixel count comes from the header: checked with nothing decoded.
    @Test func tooManyPixelsAreJudgedFromTheHeaderAlone() throws {
        let source = try #require(CGImageSourceCreateWithData(ImageFixtures.encoded(.png, width: 200, height: 200) as CFData, nil))
        #expect(AttachmentImage.checkHeader(source, formats: .init(maxPixels: 10_000))
            == .refused(.tooLarge, "This image has too many pixels."))
        #expect(AttachmentImage.checkHeader(source, formats: .init()) == nil)
    }

    @Test func aVeryLongSideIsRefusedEvenWithFewPixels() async throws {
        try await withRig { rig in
            let replies = await rig.upload(ImageFixtures.pngHeader(width: 60_000, height: 2), name: "strip.png")
            #expect(rig.error(replies) == .tooLarge)
            #expect(replies.contains { if case .attachmentError(_, _, let message) = $0 { message.contains("wide") } else { false } })
        }
        let header = AttachmentImage.Formats(maxSide: 10)
        let source = try #require(CGImageSourceCreateWithData(ImageFixtures.encoded(.png, width: 4, height: 11) as CFData, nil))
        #expect(AttachmentImage.checkHeader(source, formats: header) == .refused(.tooLarge, "This image is too wide or too tall."))
    }

    @Test func tooManyFramesAreRefused() async throws {
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, 3, nil))
        for _ in 0..<3 { CGImageDestinationAddImage(destination, ImageFixtures.image(width: 4, height: 4), nil) }
        #expect(CGImageDestinationFinalize(destination))
        try await withRig(formats: .init(maxFrames: 2)) { rig in
            #expect(await rig.error(rig.upload(data as Data, name: "anim.gif")) == .tooLarge)
        }
        try await withRig { rig in
            #expect(await rig.stored(rig.upload(data as Data, name: "anim.gif"))?.kind == .image)
        }
    }

    @Test func anImageWithoutDimensionsIsNotDecodable() throws {
        // A PNG signature and nothing else: ImageIO knows the type but finds no header.
        let truncated = Data(ImageFixtures.encoded(.png).prefix(12))
        let source = try #require(CGImageSourceCreateWithData(truncated as CFData, nil))
        #expect(AttachmentImage.checkHeader(source, formats: .init()) == .refused(.notDecodable, "This image could not be read."))
        #expect(AttachmentImage.dimensions(source) == nil)
    }

    // MARK: Off the actor

    private func service(_ root: URL, convert: @escaping @Sendable (Data, String, AttachmentImage.Formats) -> AttachmentImage.Verdict,
                         maxWaiting: Int = AttachmentService.maxConversionsWaiting) -> AttachmentService {
        var configuration = AttachmentService.Configuration(root: root, clock: { Date() })
        configuration.convert = convert
        configuration.conversions = BlockingReads(label: "test.conversions", timeout: .seconds(30), maxWaiting: maxWaiting)
        return AttachmentService(configuration)
    }

    private func upload(_ service: AttachmentService, _ data: Data, id: UUID, client: UUID) async -> [ServerMessage] {
        await service.begin(client: client, uploadId: id, sessionId: "s-1", name: "a.png", sizeBytes: Int64(data.count), sha256: data.sha256Hex)
            + service.chunk(client: client, uploadId: id, index: 0, data: data)
    }

    /// While one image is being converted, the service still answers every other upload.
    @Test func aSlowConversionHoldsUpNoOtherUpload() async throws {
        let rig = AttachmentRig()
        defer { rig.cleanup() }
        let (started, release) = (StartedFlag(), DispatchSemaphore(value: 0))
        let service = service(rig.root) { data, name, formats in
            started.set()
            release.wait()
            return AttachmentImage.classify(data, name: name, formats: formats)
        }
        let image = ImageFixtures.encoded(.png)
        let first = UUID()
        _ = await upload(service, image, id: first, client: rig.client)
        let ending = Task { await service.end(client: rig.client, uploadId: first) }
        #expect(await eventually { started.isSet })
        // The conversion is blocked: another upload still begins and takes its chunks.
        let second = UUID()
        let replies = await upload(service, image, id: second, client: rig.client)
        #expect(replies == [.attachmentProgress(uploadId: second, receivedBytes: 0),
                            .attachmentProgress(uploadId: second, receivedBytes: Int64(image.count))])
        release.signal()
        release.signal()
        #expect(rig.stored(await ending.value)?.kind == .image)
        #expect(rig.stored(await service.end(client: rig.client, uploadId: second))?.kind == .image)
        #expect(rig.incomingIsEmpty)
    }

    /// Past the queue's limit an upload is refused as busy, and its partial file goes.
    @Test func tooManyWaitingConversionsAreRefusedAsBusy() async throws {
        let rig = AttachmentRig()
        defer { rig.cleanup() }
        let release = DispatchSemaphore(value: 0)
        let service = service(rig.root, convert: { data, name, formats in
            release.wait()
            return AttachmentImage.classify(data, name: name, formats: formats)
        }, maxWaiting: 1)
        let image = ImageFixtures.encoded(.png)
        let (first, second) = (UUID(), UUID())
        _ = await upload(service, image, id: first, client: rig.client)
        _ = await upload(service, image, id: second, client: rig.client)
        let ending = Task { await service.end(client: rig.client, uploadId: first) }
        #expect(await eventually { await service.configuration.conversions.waitingCount == 1 })
        let busy = await service.end(client: rig.client, uploadId: second)
        #expect(busy == [.attachmentError(uploadId: second, code: .busy, message: AttachmentService.busyConverting)])
        #expect(!FileManager.default.fileExists(atPath: rig.root.appendingPathComponent(".incoming/\(second.uuidString).part").path))
        release.signal()
        #expect(rig.stored(await ending.value) != nil)
    }
}


/// Set once from any thread.
final class StartedFlag: Sendable {
    private let state = Mutex(false)

    var isSet: Bool { state.withLock { $0 } }

    func set() {
        state.withLock { $0 = true }
    }
}
