import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Images uploaded through the composer live in the host's own upload folder, not in the
/// session's: both drivers read them from there, by absolute path, and from nowhere else.
@Suite(.timeLimit(.minutes(1))) struct UploadImageTests {
    private func image(_ path: String?) -> Mention { Mention(kind: .image, name: "shot", path: path) }

    @Test func anUploadIsReadByItsAbsolutePathOnly() throws {
        let scratch = try ScratchHome()
        let uploads = scratch.root.appendingPathComponent("attachments/s-1").path
        try FileManager.default.createDirectory(atPath: uploads + "/inner", withIntermediateDirectories: true)
        try ClaudeAttachmentsTests.png.write(to: URL(fileURLWithPath: uploads + "/shot-0a1b.png"))
        try ClaudeAttachmentsTests.png.write(to: URL(fileURLWithPath: uploads + "/inner/deep.png"))
        try FileManager.default.createSymbolicLink(atPath: uploads + "/link.png", withDestinationPath: uploads + "/shot-0a1b.png")
        let png = ClaudeImage(mediaType: "image/png", base64: ClaudeAttachmentsTests.png.base64EncodedString())
        #expect(ClaudeAttachments.images([image(uploads + "/shot-0a1b.png")], folder: scratch.project, uploads: uploads) == .success([png]))
        #expect(ClaudeFiles.real.images([image(uploads + "/shot-0a1b.png")], scratch.project, uploads) == .success([png]))
        // Without an upload folder, below it, beside it or through a link: refused or unreadable.
        #expect(ClaudeAttachments.images([image(uploads + "/shot-0a1b.png")], folder: scratch.project) == .failure(.path))
        for path in [uploads + "/inner/deep.png", uploads + "/../s-1/shot-0a1b.png", uploads + "x/shot.png", uploads + "/"] {
            #expect(ClaudeAttachments.images([image(path)], folder: scratch.project, uploads: uploads) == .failure(.path), "\(path)")
        }
        #expect(ClaudeAttachments.images([image(uploads + "/link.png")], folder: scratch.project, uploads: uploads) == .failure(.unreadable))
        #expect(ClaudeAttachments.images([image(uploads + "/shot.png")], folder: scratch.project, uploads: uploads + "/gone") == .failure(.path))
    }

    @Test func codexNamesAnUploadByItsRealPathAndNeverAFile() throws {
        let scratch = try ScratchHome()
        let uploads = scratch.root.appendingPathComponent("attachments/s-1").path
        try FileManager.default.createDirectory(atPath: uploads, withIntermediateDirectories: true)
        try ClaudeAttachmentsTests.png.write(to: URL(fileURLWithPath: uploads + "/shot.png"))
        let real = try #require(TranscriptTailer.realPath(uploads))
        #expect(CodexAttachments.paths([image(uploads + "/shot.png")], folder: scratch.project, uploads: uploads) == .success([real + "/shot.png"]))
        #expect(CodexFiles.real.mentions([image(uploads + "/shot.png")], scratch.project, uploads) == .success([real + "/shot.png"]))
        let file = Mention(kind: .file, name: "shot", path: uploads + "/shot.png")
        #expect(CodexAttachments.paths([file], folder: scratch.project, uploads: uploads) == .failure(.path))
        #expect(CodexAttachments.paths([image(uploads + "/shot.png")], folder: scratch.project) == .failure(.path))
    }

    @Test func theUploadNameIsOneCleanComponent() {
        #expect(ClaudeAttachments.uploadName("/u/s/a.png", in: "/u/s") == "a.png")
        #expect(ClaudeAttachments.uploadName("/u/s/a.png", in: "/u/s/") == "a.png")
        for path in ["/u/s/a/b.png", "/u/s/..", "/u/s/.", "/u/sx/a.png", "/u/s/", "/u/s/a\u{1B}.png", "u/s/a.png"] {
            #expect(ClaudeAttachments.uploadName(path, in: "/u/s") == nil, "\(path)")
        }
    }
}
