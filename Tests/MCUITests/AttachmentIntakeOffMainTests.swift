import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// W4-SEC2: adding an attachment (up to 30 MB, read, checked, copied and thumbnailed)
/// never runs on the main actor; the chip appears when it is ready.
@MainActor
struct AttachmentIntakeOffMainTests {
    @Test func addReturnsAtOnceAndTheChipFollowsWhenPrepared() async throws {
        let bench = AttachmentBench()
        let model = ComposerAttachmentsModel(folder: bench.folder) { _ in }
        let image = bench.file("shot.png", AttachmentBench.image(width: 1_200, height: 900))
        #expect(model.add([.file(image), .file(image)], to: "s-1") == nil)
        // Nothing was read on the main actor: the attachments are only on their way.
        #expect(model.attachments(for: "s-1").isEmpty)
        #expect(model.preparing["s-1"] == 2)
        #expect(model.hasAttachments("s-1"))
        // Sending waits for them: nothing goes out half-prepared.
        #expect(model.isBlocked("s-1"))
        model.upload("s-1") { _ in Issue.record("nothing is ready yet") }
        #expect(model.uploading.isEmpty)
        // The room counts what is still being prepared.
        let rest = AttachmentLimits.maxPerMessage - 2
        #expect(model.add(Array(repeating: .file(image), count: rest + 1), to: "s-1") == ComposerAttachmentsModel.limitNotice)
        await model.intakeFinished("s-1")
        #expect(model.attachments(for: "s-1").count == AttachmentLimits.maxPerMessage)
        #expect(model.attachments(for: "s-1").allSatisfy { $0.state == .ready && $0.thumbnail != nil })
        #expect(model.preparing["s-1"] == nil)
        #expect(!model.isBlocked("s-1"))
    }

    @Test func aSessionThatGoesWhilePreparingGetsNothing() async throws {
        let bench = AttachmentBench()
        let model = ComposerAttachmentsModel(folder: bench.folder) { _ in }
        model.add([.file(bench.file("a.txt", Data("x".utf8)))], to: "s-1")
        let pending = model.intakes["s-1"] ?? []
        model.prune(keeping: [])
        #expect(model.preparing["s-1"] == nil)
        for task in pending { await task.value }
        #expect(model.attachments(for: "s-1").isEmpty)
        // A late result for a session nobody prepares for is dropped.
        model.finishIntake([], in: "s-9")
        #expect(model.drafts["s-9"] == nil)
    }

    @Test func theIntakeRunsOffTheMainActor() async throws {
        let bench = AttachmentBench()
        let made = await ComposerAttachmentsModel.intake([.file(bench.file("a.txt", Data("x".utf8)))], in: bench.folder)
        #expect(made.map(\.state) == [.ready])
        #expect(try await ComposerAttachmentsModel.read(made[0].localURL) == Data("x".utf8))
    }
}
