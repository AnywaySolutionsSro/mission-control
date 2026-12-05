import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// C4: the images a message names are read from the session's folder only, bounded, and
/// their type is what their first bytes say.
struct ClaudeAttachmentsTests {
    private typealias A = ClaudeAttachments
    static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13])
    static let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0, 16])
    static let webp = Data("RIFF".utf8) + Data([4, 0, 0, 0]) + Data("WEBPVP8 ".utf8)

    static func image(_ path: String?, kind: Mention.Kind = .image) -> Mention {
        Mention(kind: kind, name: "shot", path: path)
    }

    private func refusal(_ mentions: [Mention], in folder: String) -> A.Refusal? {
        if case .failure(let refusal) = A.images(mentions, folder: folder) { refusal } else { nil }
    }

    @Test func theTypeIsReadFromTheFirstBytes() {
        #expect(A.mediaType(of: Self.png) == "image/png")
        #expect(A.mediaType(of: Self.jpeg) == "image/jpeg")
        #expect(A.mediaType(of: Data("GIF87a..".utf8)) == "image/gif")
        #expect(A.mediaType(of: Data("GIF89a..".utf8)) == "image/gif")
        #expect(A.mediaType(of: Self.webp) == "image/webp")
        // Not an image the API takes, whatever it is called.
        #expect(A.mediaType(of: Data("RIFF....WAVEfmt ".utf8)) == nil)
        #expect(A.mediaType(of: Data("XXXX....WEBPVP8 ".utf8)) == nil)
        #expect(A.mediaType(of: Data("<svg onload=alert(1)>".utf8)) == nil)
        #expect(A.mediaType(of: Data("%PDF-1.7".utf8)) == nil)
        #expect(A.mediaType(of: Data([0x89, 0x50])) == nil)
        #expect(A.mediaType(of: Data()) == nil)
    }

    @Test func imagesAreAttachedInOrderAndOtherMentionsAreNotRead() throws {
        let scratch = try ScratchHome()
        try FileManager.default.createDirectory(atPath: scratch.project + "/shots", withIntermediateDirectories: true)
        try Self.png.write(to: URL(fileURLWithPath: scratch.project + "/shots/a.txt"))
        try Self.jpeg.write(to: URL(fileURLWithPath: scratch.project + "/b"))
        let mentions = [
            Self.image("shots/a.txt"), Self.image("../../etc/passwd", kind: .file), Self.image(nil, kind: .agent), Self.image("b"),
        ]
        // The name says text; the bytes say PNG.
        #expect(A.images(mentions, folder: scratch.project) == .success([
            ClaudeImage(mediaType: "image/png", base64: Self.png.base64EncodedString()),
            ClaudeImage(mediaType: "image/jpeg", base64: Self.jpeg.base64EncodedString()),
        ]))
        #expect(A.images([], folder: scratch.project) == .success([]))
    }

    @Test func aPathThatCouldLeaveTheFolderIsRefused() throws {
        let scratch = try ScratchHome()
        try Self.png.write(to: scratch.root.appendingPathComponent("outside.png"))
        for path in ["../outside.png", "/etc/hosts", "a/../../outside.png", "./a.png", "a//b.png", "~/a.png", "", "a\u{1B}[31m.png", "a\u{202E}gnp.png"] {
            #expect(refusal([Self.image(path)], in: scratch.project) == .path, "\(path.debugDescription)")
        }
        #expect(refusal([Self.image(nil)], in: scratch.project) == .path)
        #expect(refusal([Self.image(String(repeating: "p", count: 2_000))], in: scratch.project) == .path)
    }

    @Test func aLinkIsNeverFollowed() throws {
        let scratch = try ScratchHome()
        let outside = scratch.root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Self.png.write(to: outside.appendingPathComponent("a.png"))
        try FileManager.default.createSymbolicLink(atPath: scratch.project + "/link.png", withDestinationPath: outside.path + "/a.png")
        try FileManager.default.createSymbolicLink(atPath: scratch.project + "/dir", withDestinationPath: outside.path)
        #expect(refusal([Self.image("link.png")], in: scratch.project) == .unreadable)
        #expect(refusal([Self.image("dir/a.png")], in: scratch.project) == .unreadable)
    }

    @Test func onlyARegularFileThatIsAnImageIsAttached() throws {
        let scratch = try ScratchHome()
        try FileManager.default.createDirectory(atPath: scratch.project + "/folder", withIntermediateDirectories: true)
        try Data("just text".utf8).write(to: URL(fileURLWithPath: scratch.project + "/notes.png"))
        try Data().write(to: URL(fileURLWithPath: scratch.project + "/empty.png"))
        #expect(refusal([Self.image("missing.png")], in: scratch.project) == .unreadable)
        #expect(refusal([Self.image("folder")], in: scratch.project) == .unreadable)
        #expect(refusal([Self.image("notes.png")], in: scratch.project) == .type)
        #expect(refusal([Self.image("empty.png")], in: scratch.project) == .type)
        #expect(refusal([Self.image("a.png")], in: scratch.root.path + "/no-such-folder") == .unreadable)
    }

    @Test func aReadThatFailsIsUnreadable() throws {
        let scratch = try ScratchHome()
        // A folder can be opened and cannot be read as a file.
        let folder = open(scratch.project, O_RDONLY)
        defer { close(folder) }
        #expect(folder >= 0)
        #expect(A.read(descriptor: folder, limit: 100) == .failure(.unreadable))
        #expect(A.read(descriptor: -1, limit: 100) == .failure(.unreadable))
    }

    @Test func imagesAreBoundedEachAndTogether() throws {
        let scratch = try ScratchHome()
        try (Self.png + Data(count: A.maxImageBytes)).write(to: URL(fileURLWithPath: scratch.project + "/big.png"))
        try (Self.png + Data(count: A.maxImageBytes - Self.png.count)).write(to: URL(fileURLWithPath: scratch.project + "/fits.png"))
        try Self.png.write(to: URL(fileURLWithPath: scratch.project + "/small.png"))
        #expect(refusal([Self.image("big.png")], in: scratch.project) == .tooLarge)
        guard case .success(let one) = A.images([Self.image("fits.png")], folder: scratch.project) else { Issue.record("fits"); return }
        #expect(one.first?.base64.utf8.count == A.maxImageBytes / 3 * 4)
        // Two that fit alone do not fit together.
        #expect(refusal([Self.image("fits.png"), Self.image("fits.png")], in: scratch.project) == .tooLarge)
        let many = Array(repeating: Self.image("small.png"), count: A.maxImages)
        guard case .success(let all) = A.images(many, folder: scratch.project) else { Issue.record("ten small ones"); return }
        #expect(all.count == A.maxImages)
        #expect(refusal(many + [Self.image("small.png")], in: scratch.project) == .tooMany)
    }
}
