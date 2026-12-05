import Darwin
import Foundation
import Synchronization
import Testing
@testable import MCHost

/// A root holding a build folder, and a folder outside it that must survive everything.
struct RemoverFixture {
    let base: String
    let root: String
    let build: String
    let outside: String

    init() throws {
        base = realTemporaryDirectory() + "/mc-rm-" + UUID().uuidString.prefix(8)
        root = base + "/root"
        build = root + "/.build"
        outside = base + "/outside"
        for folder in [build + "/sub", outside] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        try write(build + "/a.o", "a")
        try write(build + "/sub/b.o", "b")
        try write(outside + "/keep.txt", "keep")
    }

    func write(_ path: String, _ text: String) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    func read(_ path: String) -> String? {
        FileManager.default.contents(atPath: path).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Whether anything, a dangling link included, is at `path`.
    func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    func cleanup() {
        // (Folders a test locked or made unreadable are opened again first.)
        for path in [build + "/sub/inner", build + "/sub/b.o", build + "/sub", build, root] {
            chflags(path, 0)
            chmod(path, 0o700)
        }
        try? FileManager.default.removeItem(atPath: base)
    }
}

@Suite struct SafeRemoverTests {
    @Test func aTreeIsRemovedWithoutFollowingLinks() throws {
        let f = try RemoverFixture()
        defer { f.cleanup() }
        try FileManager.default.createSymbolicLink(atPath: f.build + "/link", withDestinationPath: "../../outside/keep.txt")
        try FileManager.default.createSymbolicLink(atPath: f.build + "/sub/folder", withDestinationPath: f.outside)
        try FileManager.default.createSymbolicLink(atPath: f.build + "/dangling", withDestinationPath: f.base + "/nothing")
        let id = try #require(SafeRemover.identity(of: f.build))
        try SafeRemover.removeTree(at: f.build, expected: id, inside: f.root)
        #expect(!f.exists(f.build))
        #expect(f.exists(f.root))
        #expect(f.read(f.outside + "/keep.txt") == "keep")
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.outside) == ["keep.txt"])
    }

    @Test func aHardLinkedFileKeepsItsOtherName() throws {
        let f = try RemoverFixture()
        defer { f.cleanup() }
        try f.write(f.outside + "/twin.txt", "twin")
        try FileManager.default.linkItem(atPath: f.outside + "/twin.txt", toPath: f.build + "/sub/twin.txt")
        let id = try #require(SafeRemover.identity(of: f.build))
        try SafeRemover.removeTree(at: f.build, expected: id, inside: f.root)
        #expect(!f.exists(f.build))
        #expect(f.read(f.outside + "/twin.txt") == "twin")
    }

    @Test func aFolderSwappedAfterClassificationIsNotRemoved() throws {
        let f = try RemoverFixture()
        defer { f.cleanup() }
        let documents = f.base + "/documents"
        try FileManager.default.createDirectory(atPath: documents, withIntermediateDirectories: true)
        try f.write(documents + "/thesis.txt", "years")
        let id = try #require(SafeRemover.identity(of: f.build))
        // Swapped for a link.
        try FileManager.default.moveItem(atPath: f.build, toPath: f.base + "/moved")
        try FileManager.default.createSymbolicLink(atPath: f.build, withDestinationPath: documents)
        #expect(throws: SafeRemover.Failure.changed) { try SafeRemover.removeTree(at: f.build, expected: id, inside: f.root) }
        #expect(f.exists(documents + "/thesis.txt"))
        // Swapped for another folder: not the one that was classified.
        try FileManager.default.removeItem(atPath: f.build)
        try FileManager.default.moveItem(atPath: documents, toPath: f.build)
        #expect(throws: SafeRemover.Failure.changed) { try SafeRemover.removeTree(at: f.build, expected: id, inside: f.root) }
        #expect(f.exists(f.build + "/thesis.txt"))
        // Swapped for a file.
        try FileManager.default.removeItem(atPath: f.build)
        try f.write(f.build, "a file now")
        #expect(throws: SafeRemover.Failure.changed) { try SafeRemover.removeTree(at: f.build, expected: id, inside: f.root) }
        #expect(throws: SafeRemover.Failure.changed) {
            try SafeRemover.removeTree(at: f.build + "/below", expected: id, inside: f.root)
        }
        // Gone, or its parent gone.
        try FileManager.default.removeItem(atPath: f.build)
        #expect(throws: SafeRemover.Failure.changed) { try SafeRemover.removeTree(at: f.build, expected: id, inside: f.root) }
        #expect(throws: SafeRemover.Failure.changed) {
            try SafeRemover.removeTree(at: f.root + "/gone/.build", expected: id, inside: f.root)
        }
        // Still what was classified, where it was moved to: only the place counts.
        #expect(f.read(f.base + "/moved/a.o") == "a")
    }

    @Test func aFolderReachedThroughALinkIsNotRemoved() throws {
        let f = try RemoverFixture()
        defer { f.cleanup() }
        // The classified path's parent became a link to the folder that holds the real one.
        let real = f.base + "/elsewhere"
        try FileManager.default.createDirectory(atPath: real + "/.build", withIntermediateDirectories: true)
        try f.write(real + "/.build/precious", "p")
        try FileManager.default.createSymbolicLink(atPath: f.root + "/alias", withDestinationPath: real)
        let id = try #require(SafeRemover.identity(of: real + "/.build"))
        #expect(throws: SafeRemover.Failure.changed) {
            try SafeRemover.removeTree(at: f.root + "/alias/.build", expected: id, inside: f.root)
        }
        #expect(f.read(real + "/.build/precious") == "p")
    }

    @Test func aPathOutsideItsRootIsRefused() throws {
        let f = try RemoverFixture()
        defer { f.cleanup() }
        let other = f.outside
        let otherId = try #require(SafeRemover.identity(of: other))
        let id = try #require(SafeRemover.identity(of: f.build))
        let rootId = try #require(SafeRemover.identity(of: f.root))
        #expect(throws: SafeRemover.Failure.outside) { try SafeRemover.removeTree(at: other, expected: otherId, inside: f.root) }
        // The root itself, a path that climbs out or is not plain, a relative one, a root that is not there.
        #expect(throws: SafeRemover.Failure.outside) { try SafeRemover.removeTree(at: f.root, expected: rootId, inside: f.root) }
        for path in [f.root + "/../outside", f.root + "/./.build", f.root + "//.build", f.root + "/.build/", "root/.build", ""] {
            #expect(throws: SafeRemover.Failure.outside, "\(path)") { try SafeRemover.removeTree(at: path, expected: otherId, inside: f.root) }
        }
        #expect(throws: SafeRemover.Failure.outside) { try SafeRemover.removeTree(at: f.build, expected: id, inside: f.base + "/missing") }
        // A root named through a link is taken by where it really is.
        try FileManager.default.createSymbolicLink(atPath: f.base + "/rootlink", withDestinationPath: f.root)
        #expect(throws: SafeRemover.Failure.outside) {
            try SafeRemover.removeTree(at: f.base + "/rootlink/.build", expected: id, inside: f.base + "/rootlink")
        }
        #expect(f.read(f.outside + "/keep.txt") == "keep" && f.read(f.build + "/a.o") == "a")
    }

    @Test func aLinkHasNoIdentity() throws {
        let f = try RemoverFixture()
        defer { f.cleanup() }
        let linkToFolder = f.root + "/link"
        try FileManager.default.createSymbolicLink(atPath: linkToFolder, withDestinationPath: f.build)
        #expect(SafeRemover.identity(of: linkToFolder) == nil)
        #expect(SafeRemover.identity(of: f.root + "/missing") == nil)
        #expect(SafeRemover.identity(of: f.build) != nil)
        #expect(SafeRemover.identity(of: f.build) != SafeRemover.identity(of: f.build + "/sub"))
    }

    @Test func aFileIsNotATree() throws {
        let f = try RemoverFixture()
        defer { f.cleanup() }
        let id = try #require(SafeRemover.identity(of: f.build + "/a.o"))
        #expect(throws: SafeRemover.Failure.notADirectory) { try SafeRemover.removeTree(at: f.build + "/a.o", expected: id, inside: f.root) }
        #expect(f.read(f.build + "/a.o") == "a")
    }

    @Test func aMountedVolumeInsideIsNotEntered() throws {
        let f = try RemoverFixture()
        defer { f.cleanup() }
        try FileManager.default.createDirectory(atPath: f.build + "/mounted", withIntermediateDirectories: true)
        try f.write(f.build + "/mounted/disk.img", "other volume")
        let id = try #require(SafeRemover.identity(of: f.build))
        // As if `mounted` were another volume's root: its device is not the tree's.
        let walk = SafeRemover.Walk(device: { name, device in name == "mounted" ? device + 1 : device })
        #expect(throws: SafeRemover.Failure.failed(errno: EXDEV)) {
            try SafeRemover.removeTree(at: f.build, expected: id, inside: f.root, walk: walk)
        }
        #expect(f.read(f.build + "/mounted/disk.img") == "other volume")
    }

    @Test func readOnlyFoldersOfTheUsersAreOpenedUpAndRemoved() throws {
        let f = try RemoverFixture()
        defer { f.cleanup() }
        // As a module cache writes them: folders that may not change, one that may not even be read.
        try FileManager.default.createDirectory(atPath: f.build + "/sub/inner", withIntermediateDirectories: true)
        try f.write(f.build + "/sub/inner/c.o", "c")
        let id = try #require(SafeRemover.identity(of: f.build))
        chmod(f.build + "/sub/inner", 0o000)
        chmod(f.build + "/sub", 0o500)
        chmod(f.build, 0o500)
        // A link in the tree to a read-only folder outside: unlinked, and its target keeps its mode.
        chmod(f.outside, 0o500)
        defer { chmod(f.outside, 0o700) }
        try FileManager.default.createSymbolicLink(atPath: f.base + "/link", withDestinationPath: f.outside)
        chmod(f.build, 0o700)
        try FileManager.default.moveItem(atPath: f.base + "/link", toPath: f.build + "/link")
        chmod(f.build, 0o500)
        try SafeRemover.removeTree(at: f.build, expected: id, inside: f.root)
        #expect(!f.exists(f.build))
        var info = stat()
        #expect(lstat(f.outside, &info) == 0 && info.st_mode & 0o777 == 0o500)
        #expect(f.read(f.outside + "/keep.txt") == "keep")
    }

    @Test func whatCannotBeRemovedStopsTheWalkWithItsError() throws {
        let f = try RemoverFixture()
        defer { f.cleanup() }
        try FileManager.default.createDirectory(atPath: f.build + "/sub/inner", withIntermediateDirectories: true)
        let id = try #require(SafeRemover.identity(of: f.build))
        func fails(_ code: Int32, _ walk: SafeRemover.Walk = SafeRemover.Walk()) {
            #expect(throws: SafeRemover.Failure.failed(errno: code)) {
                try SafeRemover.removeTree(at: f.build, expected: id, inside: f.root, walk: walk)
            }
        }
        // Deeper than the walk goes.
        fails(ENAMETOOLONG, SafeRemover.Walk(maxDepth: 0))
        #expect(f.read(f.build + "/sub/b.o") == "b")
        // A folder that cannot be read: its descriptor is closed again. Tests run in parallel and
        // the kernel hands out the lowest free number, so another test may already hold that
        // number again: what counts is that it no longer refers to this folder.
        let seen = Mutex<[(descriptor: Int32, folder: SafeRemover.Identity?)]>([])
        fails(ENOMEM, SafeRemover.Walk(list: { descriptor in
            seen.withLock { $0.append((descriptor, Self.identity(ofOpen: descriptor))) }
            errno = ENOMEM
            return nil
        }))
        let listed = try #require(seen.withLock { $0.count == 1 ? $0.first : nil })
        #expect(listed.folder == id)
        #expect(Self.identity(ofOpen: listed.descriptor) != id)
        // A folder locked against every change (the immutable flag) cannot be opened up...
        chmod(f.build + "/sub/inner", 0o000)
        chflags(f.build + "/sub/inner", UInt32(UF_IMMUTABLE))
        fails(EACCES)
        chflags(f.build + "/sub/inner", 0)
        // ...nor can a name be taken out of one: an emptied folder, or a file.
        chflags(f.build + "/sub", UInt32(UF_IMMUTABLE))
        fails(EPERM)
        #expect(f.exists(f.build + "/sub/inner"))
        chflags(f.build + "/sub", 0)
        try FileManager.default.removeItem(atPath: f.build + "/sub/inner")
        chflags(f.build + "/sub/b.o", UInt32(UF_IMMUTABLE))
        fails(EPERM)
        #expect(f.read(f.build + "/sub/b.o") == "b")
        chflags(f.build + "/sub/b.o", 0)
        // Emptied, but its own name cannot be taken out of a folder outside the tree, which is not opened up.
        chmod(f.root, 0o500)
        fails(EACCES)
        #expect(f.exists(f.build) && !f.exists(f.build + "/sub"))
        // A parent that cannot be read is an error of its own, not "changed".
        chmod(f.root, 0o300)
        fails(EACCES)
    }

    /// The device and inode an open descriptor refers to; nil when it is not open.
    static func identity(ofOpen descriptor: Int32) -> SafeRemover.Identity? {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return nil }
        return SafeRemover.Identity(device: info.st_dev, inode: info.st_ino)
    }
}
