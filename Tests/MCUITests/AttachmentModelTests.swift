import AppKit
import Foundation
import ImageIO
import MCClient
import MCProtocol
import Testing
import UniformTypeIdentifiers
@testable import MCUI

/// Files, images and a fake host for the composer's attachments.
@MainActor
final class AttachmentBench {
    let base: URL
    var folder: URL { base.appendingPathComponent("copies") }
    private var received: [UUID: Int64] = [:]
    /// What the fake host answers `endAttachment` with; nil stores the file.
    var endReply: ((UUID) -> ServerMessage)?
    /// The host answers nothing at all.
    var silent = false

    init() {
        base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mc-attach-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: base) }

    func file(_ name: String, _ data: Data) -> URL {
        let url = base.appendingPathComponent(name)
        try? data.write(to: url)
        return url
    }

    static func image(_ type: UTType = .png, width: Int = 64, height: Int = 40, gray: CGFloat = 0.5) -> Data {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.15, green: gray, blue: 0.85, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 1, green: 0.8, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: width / 4, y: height / 4, width: width / 2, height: height / 2))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    /// A model whose messages go to this bench's fake host and come back through `model`.
    func attach(to model: AppModel, sent: SentMessages) {
        model.attachments = ComposerAttachmentsModel(folder: folder, timing: .init(replyTimeout: .seconds(60), storeTimeout: .seconds(60))) {
            [weak model] message in model?.onSend(message)
        }
        model.onSend = { [weak self, weak model] message in
            sent.record(message)
            guard let self, let model else { return }
            for reply in self.replies(to: message) {
                model.apply(reply)
            }
        }
    }

    func replies(to message: ClientMessage) -> [ServerMessage] {
        guard !silent else { return [] }
        switch message {
        case .beginAttachment(let id, _, _, _, _):
            received[id] = 0
            return [.attachmentProgress(uploadId: id, receivedBytes: 0)]
        case .attachmentChunk(let id, _, let data):
            let total = (received[id] ?? 0) + Int64(data.count)
            received[id] = total
            return [.attachmentProgress(uploadId: id, receivedBytes: total)]
        case .endAttachment(let id):
            if let endReply { return [endReply(id)] }
            return [.attachmentStored(AttachmentStored(uploadId: id, path: "/studio/att/\(id.uuidString).png", kind: .image, sizeBytes: 9))]
        default:
            return []
        }
    }
}

/// Polls on the main actor for up to about 60 s (a loaded machine is slow).
@MainActor
func until(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<6_000 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

@MainActor
struct AttachmentIntakeTests {
    @Test func filesAreCopiedWithThumbnailsOrRefusedWithAReason() throws {
        let bench = AttachmentBench()
        let png = bench.file("Screen Shot.png", AttachmentBench.image())
        let image = AttachmentIntake.make(.file(png), in: bench.folder)
        #expect(image.state == .ready)
        #expect(image.kind == .image)
        #expect(image.thumbnail != nil)
        #expect(image.localURL.deletingLastPathComponent() == bench.folder)
        #expect(image.localURL.pathExtension == "png")
        let attributes = try FileManager.default.attributesOfItem(atPath: image.localURL.path)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)

        let text = AttachmentIntake.make(.file(bench.file("notes", Data("hi".utf8))), in: bench.folder)
        #expect(text.kind == .file && text.thumbnail == nil && text.state == .ready)
        #expect(text.localURL.pathExtension == "bin")

        func reason(_ url: URL) -> ComposerAttachment.State { AttachmentIntake.make(.file(url), in: bench.folder).state }
        #expect(reason(bench.base) == .refused(AttachmentIntake.Refusal.folder))
        #expect(reason(bench.base.appendingPathComponent("missing.txt")) == .refused(AttachmentIntake.Refusal.unreadable))
        #expect(reason(bench.file("empty.txt", Data())) == .refused(AttachmentIntake.Refusal.empty))
        #expect(reason(bench.file("old.bmp", Data("b".utf8))) == .refused(AttachmentIntake.Refusal.unsupported))
        #expect(reason(bench.file("fake.png", Data("nope".utf8))) == .refused(AttachmentIntake.Refusal.image))
        // W4-SEC2: a file named like a secret is never copied or sent.
        for secret in [".env", "prod.env", "id_rsa", "credentials.json"] {
            #expect(reason(bench.file(secret, Data("TOKEN=1".utf8))) == .refused(AttachmentIntake.Refusal.sensitive))
        }
        let big = bench.file("big.txt", Data())
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(AttachmentLimits.maxFileBytes + 1))
        try handle.close()
        #expect(reason(big) == .refused("Too big (files up to 10 MB)"))
        let locked = bench.file("locked.txt", Data("x".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        #expect(reason(locked) == .refused(AttachmentIntake.Refusal.unreadable))
    }

    @Test func pastedImagesBecomePNGs() throws {
        let bench = AttachmentBench()
        let pasted = AttachmentIntake.make(.imageData(AttachmentBench.image(.tiff)), in: bench.folder)
        #expect(pasted.name == AttachmentIntake.pastedName)
        #expect(pasted.state == .ready)
        let copy = try Data(contentsOf: pasted.localURL)
        let source = try #require(CGImageSourceCreateWithData(copy as CFData, nil))
        #expect(CGImageSourceGetType(source) as String? == UTType.png.identifier)
        #expect(AttachmentIntake.make(.imageData(Data("no".utf8)), in: bench.folder).state == .refused(AttachmentIntake.Refusal.image))
        #expect(AttachmentIntake.pixelCount(CGImageSourceCreateWithData(AttachmentBench.image() as CFData, nil)!) == 64 * 40)
        let tooBig = AttachmentIntake.fromImageData(AttachmentBench.image(), in: bench.folder, limit: 10)
        #expect(tooBig.state == .refused("Too big (images up to 30 MB)"))
    }

    @Test func aCopyThatCannotBeWrittenIsRefused() throws {
        let bench = AttachmentBench()
        try Data().write(to: bench.folder)
        let attachment = AttachmentIntake.make(.file(bench.file("a.txt", Data("x".utf8))), in: bench.folder)
        #expect(attachment.state == .refused(AttachmentIntake.Refusal.unreadable))
    }

    @Test func captionsAndHelpers() {
        func attachment(_ state: ComposerAttachment.State) -> ComposerAttachment {
            ComposerAttachment(
                id: UUID(), name: "a.png", kind: .image, localURL: URL(fileURLWithPath: "/tmp/a.png"), sizeBytes: 2048,
                thumbnail: nil, state: state)
        }
        #expect(attachment(.ready).caption == ByteCountFormatter.string(fromByteCount: 2048, countStyle: .file))
        #expect(attachment(.uploaded(path: "/p")).hostPath == "/p")
        #expect(attachment(.ready).hostPath == nil)
        #expect(attachment(.uploading(0.426)).caption == "Uploading 43%")
        #expect(attachment(.uploading(7)).caption == "Uploading 100%")
        #expect(attachment(.failed("Upload failed")).caption == "Upload failed")
        #expect(attachment(.refused("Too big")).isRefused)
        #expect(!attachment(.failed("x")).isRefused)
        #expect(AttachmentIntake.safeExtension("a.tar.gz") == "gz")
        #expect(AttachmentIntake.safeExtension("a.verylongextension") == "bin")
        #expect(AttachmentIntake.safeExtension("a.p$g") == "bin")
        #expect(AttachmentIntake.encodePNG(AttachmentBench.cgImage(), type: .plainText) == nil)
    }
}

extension AttachmentBench {
    static func cgImage() -> CGImage {
        let source = CGImageSourceCreateWithData(image() as CFData, nil)!
        return CGImageSourceCreateImageAtIndex(source, 0, nil)!
    }
}

@MainActor
struct ComposerAttachmentsModelTests {
    func model(_ bench: AttachmentBench) -> (AppModel, SentMessages) {
        let sent = SentMessages()
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        bench.attach(to: model, sent: sent)
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.show(.sessions)
        model.select(session: "s-9b10")
        return (model, sent)
    }

    @Test func sendingUploadsEveryAttachmentThenTypesTheMessageWithThePaths() async throws {
        let bench = AttachmentBench()
        let (model, sent) = model(bench)
        model.addComposerAttachments([.file(bench.file("one.png", AttachmentBench.image())), .imageData(AttachmentBench.image(.tiff))])
        await model.attachments.intakeFinished("s-9b10")
        #expect(model.composerAttachments.count == 2)
        model.composerDraft = "  What is wrong here?  "
        model.sendComposer()
        #expect(model.isUploadingAttachments)
        #expect(await until { !model.isUploadingAttachments })
        let texts = sent.all.compactMap { message -> String? in
            if case .sendText("s-9b10", let text, _, _, _) = message { return text }
            return nil
        }
        let paths = model.sentAttachments.keys.sorted()
        #expect(paths.count == 2)
        #expect(texts.count == 1)
        #expect(texts.first?.hasPrefix("What is wrong here?\n\n/studio/att/") == true)
        #expect(Set(texts.first?.split(separator: "\n").suffix(2).map(String.init) ?? []) == Set(paths))
        #expect(model.composerAttachments.isEmpty)
        #expect(model.composerDraft.isEmpty)
    }

    @Test func attachmentsAloneCanBeSentAndTextTypedMeanwhileStays() async throws {
        let bench = AttachmentBench()
        let (model, sent) = model(bench)
        model.addComposerAttachments([.file(bench.file("a.txt", Data("x".utf8)))])
        await model.attachments.intakeFinished("s-9b10")
        model.sendComposer()
        model.composerDraft = "typed while uploading"
        #expect(await until { !model.isUploadingAttachments })
        #expect(sent.all.contains { if case .sendText(_, let text, _, _, _) = $0 { text.hasPrefix("/studio/att/") } else { false } })
        #expect(model.composerDraft == "typed while uploading")
    }

    @Test func aFailedUploadKeepsTheDraftAndSendTriesAgain() async throws {
        let bench = AttachmentBench()
        let (model, sent) = model(bench)
        bench.endReply = { .attachmentError(uploadId: $0, code: .busy, message: "Too many") }
        model.addComposerAttachments([.file(bench.file("a.txt", Data("x".utf8)))])
        await model.attachments.intakeFinished("s-9b10")
        model.composerDraft = "keep me"
        model.sendComposer()
        #expect(await until { !model.isUploadingAttachments })
        #expect(model.composerAttachments.first?.state == .failed("Upload failed. Send to try again"))
        #expect(model.composerDraft == "keep me")
        #expect(!sent.all.contains { if case .sendText = $0 { true } else { false } })
        bench.endReply = nil
        model.sendComposer()
        #expect(await until { model.composerAttachments.isEmpty })
        #expect(sent.all.contains { if case .sendText(_, let text, _, _, _) = $0 { text.hasPrefix("keep me\n\n") } else { false } })
    }

    @Test func aRefusedFileBlocksSendingUntilRemoved() async throws {
        let bench = AttachmentBench()
        let (model, sent) = model(bench)
        bench.endReply = { .attachmentError(uploadId: $0, code: .notDecodable, message: "This image could not be read.") }
        model.addComposerAttachments([.file(bench.file("a.png", AttachmentBench.image()))])
        await model.attachments.intakeFinished("s-9b10")
        model.sendComposer()
        #expect(await until { !model.isUploadingAttachments })
        let refused = try #require(model.composerAttachments.first)
        #expect(refused.state == .refused("This image could not be read."))
        let before = sent.all.count
        model.sendComposer()
        #expect(sent.all.count == before)
        model.removeComposerAttachment(refused.id)
        #expect(model.composerAttachments.isEmpty)
    }

    @Test func offlineAttachmentsFailWithoutUploading() async {
        let bench = AttachmentBench()
        let (model, sent) = model(bench)
        model.addComposerAttachments([.file(bench.file("a.txt", Data("x".utf8)))])
        await model.attachments.intakeFinished("s-9b10")
        model.apply(ConnectionState.reconnecting(attempt: 1))
        let before = sent.all.count
        model.sendComposer()
        #expect(sent.all.count == before)
        #expect(model.composerAttachments.first?.state == .failed(AppModel.attachmentsOfflineReason))
    }

    @Test func limitsSelectionAndPruning() async throws {
        let bench = AttachmentBench()
        let (model, _) = model(bench)
        let file = bench.file("a.txt", Data("x".utf8))
        model.addComposerAttachments([])
        model.addComposerAttachments(Array(repeating: .file(file), count: AttachmentLimits.maxPerMessage + 2))
        await model.attachments.intakeFinished("s-9b10")
        #expect(model.composerAttachments.count == AttachmentLimits.maxPerMessage)
        #expect(model.toast?.message == ComposerAttachmentsModel.limitNotice)
        model.addComposerAttachments([.file(file)])
        await model.attachments.intakeFinished("s-9b10")
        #expect(model.composerAttachments.count == AttachmentLimits.maxPerMessage)
        // Nothing selected: nothing to add to or remove from.
        model.selection.sessionId = nil
        #expect(model.composerAttachments.isEmpty)
        #expect(!model.isUploadingAttachments)
        model.addComposerAttachments([.file(file)])
        await model.attachments.intakeFinished("s-9b10")
        model.removeComposerAttachment(UUID())
        // A message whose session went is not sent.
        model.finishAttachmentSend("s-gone", draft: "", paths: ["/p"])
        // A session that goes takes its attachments with it.
        bench.silent = true
        model.select(session: "s-9b10")
        model.sendComposer()
        #expect(model.isUploadingAttachments)
        model.apply(.event(seq: 2, .sessionRemoved(id: "s-9b10")))
        #expect(model.attachments.drafts["s-9b10"] == nil)
        #expect(!model.attachments.uploading.contains("s-9b10"))
    }

    @Test func theModelOnItsOwn() async throws {
        let bench = AttachmentBench()
        let model = ComposerAttachmentsModel(folder: bench.folder) { _ in }
        let file = bench.file("a.txt", Data("x".utf8))
        model.add([.file(file)], to: "s-1")
        await model.intakeFinished("s-1")
        let id = try #require(model.attachments(for: "s-1").first?.id)
        // Removing one of two keeps the other.
        model.add([.file(file)], to: "s-5")
        await model.intakeFinished("s-5")
        model.add([.file(file)], to: "s-5")
        await model.intakeFinished("s-5")
        model.remove(try #require(model.attachments(for: "s-5").first?.id), from: "s-5")
        #expect(model.attachments(for: "s-5").count == 1)
        // Nothing to upload, or already uploading: nothing starts.
        model.upload("s-2") { _ in Issue.record("nothing to send") }
        model.upload("s-1") { _ in }
        model.upload("s-1") { _ in Issue.record("not twice") }
        // Removing while uploading is ignored; progress after the end too.
        model.remove(id, from: "s-1")
        #expect(model.attachments(for: "s-1").count == 1)
        model.progress(UUID(), in: "s-1", 0.5)
        model.prune(keeping: [])
        #expect(await until { model.uploading.isEmpty })
        model.add([.file(file)], to: "s-3")
        await model.intakeFinished("s-3")
        let attachment = try #require(model.attachments(for: "s-3").first)
        model.progress(attachment.id, in: "s-3", 0.5)
        #expect(model.attachments(for: "s-3").first?.state == .ready)
        model.failAll("s-3", reason: "down")
        #expect(model.attachments(for: "s-3").first?.state == .failed("down"))
        model.finishSend("s-3")
        #expect(model.sent.isEmpty)
        #expect(model.attachments(for: "s-3").isEmpty)
        // A copy that vanished fails its upload.
        model.add([.file(file)], to: "s-4")
        await model.intakeFinished("s-4")
        let copy = try #require(model.attachments(for: "s-4").first)
        try FileManager.default.removeItem(at: copy.localURL)
        model.upload("s-4") { _ in Issue.record("nothing was stored") }
        #expect(await until { model.uploading.isEmpty })
        #expect(model.attachments(for: "s-4").first?.state == .failed("Upload failed. Send to try again"))
    }

    @Test func theAppsOwnModelSendsThroughTheConnection() async throws {
        let bench = AttachmentBench()
        let sent = SentMessages()
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.show(.sessions)
        model.select(session: "s-9b10")
        model.addComposerAttachments([.file(bench.file("a.txt", Data("x".utf8)))])
        await model.attachments.intakeFinished("s-9b10")
        let copy = try #require(model.composerAttachments.first?.localURL)
        defer { try? FileManager.default.removeItem(at: copy) }
        model.sendComposer()
        #expect(await until { sent.all.contains { if case .beginAttachment = $0 { true } else { false } } })
        model.attachments.prune(keeping: [])
    }

    @Test func failuresMapToChipStates() {
        #expect(ComposerAttachmentsModel.failure(AttachmentUploadError.timedOut) == .failed("Upload failed. Send to try again"))
        #expect(ComposerAttachmentsModel.failure(AttachmentUploadError.host(.tooLarge, "big")) == .refused("big"))
        #expect(ComposerAttachmentsModel.failure(AttachmentUploadError.host(.unsupported, "no")) == .refused("no"))
        #expect(ComposerAttachmentsModel.failure(AttachmentUploadError.host(.hashMismatch, "x")) == .failed("Upload failed. Send to try again"))
    }

    @Test func oldCopiesAreSweptAtStart() throws {
        let bench = AttachmentBench()
        try FileManager.default.createDirectory(at: bench.folder, withIntermediateDirectories: true)
        let old = bench.folder.appendingPathComponent("old.png")
        let fresh = bench.folder.appendingPathComponent("fresh.png")
        try Data("o".utf8).write(to: old)
        try Data("f".utf8).write(to: fresh)
        try FileManager.default.setAttributes([.modificationDate: Fixtures.ago(8 * 24 * 60 * 60)], ofItemAtPath: old.path)
        try FileManager.default.setAttributes([.modificationDate: Fixtures.now], ofItemAtPath: fresh.path)
        _ = ComposerAttachmentsModel(folder: bench.folder, now: Fixtures.now) { _ in }
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: fresh.path))
        // No folder yet: nothing to sweep.
        _ = ComposerAttachmentsModel(folder: bench.base.appendingPathComponent("none")) { _ in }
        #expect(ComposerAttachmentsModel.defaultFolder.lastPathComponent.hasPrefix("mc-attachments-"))
    }
}

/// Fix round 3: an attachment message that could not go keeps everything, and Send says why.
@MainActor
struct RefusedAttachmentSendTests {
    let base = ComposerAttachmentsModelTests()

    @Test func aFailedLinkKeepsTheDraftAndTheAttachments() async throws {
        let bench = AttachmentBench()
        let (model, sent) = base.model(bench)
        model.addComposerAttachments([.file(bench.file("a.txt", Data("x".utf8)))])
        await model.attachments.intakeFinished("s-9b10")
        model.composerDraft = "look"
        model.apply(.failed("gone"))
        model.finishAttachmentSend("s-9b10", draft: "look", paths: ["/studio/att/a.txt"])
        #expect(model.composerDraft == "look")
        #expect(model.composerAttachments.count == 1)
        #expect(!sent.all.contains { $0.sentClientId != nil })
    }

    @Test func aRefusedSendKeepsTheUploadsAndSendWhileReconnectingSaysWhy() async throws {
        let bench = AttachmentBench()
        let (model, _) = base.model(bench)
        model.addComposerAttachments([.file(bench.file("a.txt", Data("x".utf8)))])
        await model.attachments.intakeFinished("s-9b10")
        model.composerDraft = "look"
        model.sendComposer()
        // The link drops while it uploads, and the offline queue is already full.
        model.apply(.reconnecting(attempt: 1))
        for n in 0..<OfflineQueue.capacity {
            model.sendText(sessionId: "s-c04e", text: "m\(n)")
        }
        #expect(await until { !model.isUploadingAttachments })
        #expect(model.composerDraft == "look")
        #expect(model.composerAttachments.allSatisfy { $0.hostPath != nil } && model.composerAttachments.count == 1)
        model.dismissToast()
        model.sendComposer()
        #expect(model.toast?.message == AppModel.attachmentsOfflineReason)
    }
}
