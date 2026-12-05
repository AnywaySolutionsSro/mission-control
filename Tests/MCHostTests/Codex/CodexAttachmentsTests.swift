import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X4: the files a message names, checked on disk before Codex is given their paths
/// (`CodexAttachments`). Every file is in a folder the test makes and removes.
@Suite struct CodexAttachmentsTests {
    /// A real folder with `a.txt`, `shot.png`, `sub/b.txt`, a symlink to a file, a symlink
    /// to a folder, and a symlink that points out of it.
    private func withFolder(_ body: (_ folder: String, _ real: String) throws -> Void) throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("octopod-x4-" + UUID().uuidString)
        try files.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        try Data("a".utf8).write(to: folder.appendingPathComponent("a.txt"))
        try Data("png".utf8).write(to: folder.appendingPathComponent("shot.png"))
        try Data("b".utf8).write(to: folder.appendingPathComponent("sub/b.txt"))
        try files.createSymbolicLink(atPath: folder.appendingPathComponent("link.txt").path, withDestinationPath: "a.txt")
        try files.createSymbolicLink(atPath: folder.appendingPathComponent("linked").path, withDestinationPath: "sub")
        try files.createSymbolicLink(atPath: folder.appendingPathComponent("out").path, withDestinationPath: "/etc/hosts")
        let real = try #require(TranscriptTailer.realPath(folder.path))
        try body(folder.path, real)
    }

    private func file(_ path: String?) -> Mention { Mention(kind: .file, name: "f", path: path) }
    private func image(_ path: String?) -> Mention { Mention(kind: .image, name: "i", path: path) }

    @Test func filesUnderTheFolderAreNamedByItsRealPath() throws {
        try withFolder { folder, real in
            let mentions = [file("a.txt"), image("shot.png"), Mention(kind: .skill, name: "s", path: "/etc/passwd"), file("sub/b.txt"), file("sub")]
            #expect(CodexAttachments.paths(mentions, folder: folder) == .success([
                real + "/a.txt", real + "/shot.png", real + "/sub/b.txt", real + "/sub",
            ]))
            #expect(CodexAttachments.paths([], folder: folder) == .success([]))
            #expect(CodexFiles.real.mentions([file("a.txt")], folder, nil) == .success([real + "/a.txt"]))
        }
    }

    /// No symlink is followed anywhere on the way, wherever it points.
    @Test func aSymlinkIsNeverFollowed() throws {
        try withFolder { folder, _ in
            for path in ["link.txt", "linked/b.txt", "linked", "out"] {
                #expect(CodexAttachments.paths([file(path)], folder: folder) == .failure(.unreadable), "\(path)")
                #expect(CodexAttachments.paths([image(path)], folder: folder) == .failure(.unreadable), "\(path)")
            }
        }
    }

    @Test func whatIsNotThereOrNotAFileIsRefused() throws {
        try withFolder { folder, _ in
            #expect(CodexAttachments.paths([file("missing.txt")], folder: folder) == .failure(.unreadable))
            // A folder can be mentioned as a file, never as an image.
            #expect(CodexAttachments.paths([image("sub")], folder: folder) == .failure(.unreadable))
            // One refusal refuses them all: nothing is sent without a file the user chose.
            #expect(CodexAttachments.paths([file("a.txt"), file("missing.txt")], folder: folder) == .failure(.unreadable))
            #expect(CodexAttachments.paths([file("a.txt")], folder: folder + "/nowhere") == .failure(.unreadable))
        }
    }

    @Test func aPathThatCouldLeaveTheFolderIsRefusedBeforeTheDiskIsRead() throws {
        try withFolder { folder, _ in
            for path in ["/etc/hosts", "../a.txt", "sub/../a.txt", "sub//b.txt", "./a.txt", "sub/", "~/a.txt", "a\u{202E}.txt", ""] {
                #expect(CodexAttachments.paths([file(path)], folder: folder) == .failure(.path), "\(path)")
            }
            #expect(CodexAttachments.paths([image(nil)], folder: folder) == .failure(.path))
        }
    }

    @Test func anImageHasASizeLimitAndAFileHasNone() throws {
        try withFolder { folder, real in
            let big = URL(fileURLWithPath: folder).appendingPathComponent("big.png")
            try Data().write(to: big)
            let handle = try FileHandle(forWritingTo: big)
            // A sparse file: the size without the bytes.
            try handle.truncate(atOffset: UInt64(CodexAttachments.maxImageBytes))
            #expect(CodexAttachments.paths([image("big.png")], folder: folder) == .success([real + "/big.png"]))
            try handle.truncate(atOffset: UInt64(CodexAttachments.maxImageBytes) + 1)
            try handle.close()
            #expect(CodexAttachments.paths([image("big.png")], folder: folder) == .failure(.tooLarge))
            #expect(CodexAttachments.paths([file("big.png")], folder: folder) == .success([real + "/big.png"]))
        }
    }
}
