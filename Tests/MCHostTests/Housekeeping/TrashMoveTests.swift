import Darwin
import Foundation
import Testing
@testable import MCHost

/// `TrashMove`'s refusals that come from the system rather than from what it checks: each
/// is reported with its errno, and nothing is moved.
@Suite struct TrashMoveTests {
    /// A temporary folder with a `.Trash` holding the folder `item`, and a `back` folder to
    /// restore into.
    struct Folders {
        let base: String
        let trash: String
        let back: String
        let identity: SafeRemover.Identity

        init() throws {
            base = realTemporaryDirectory() + "/mc-trash-" + UUID().uuidString.prefix(8)
            trash = base + "/.Trash"
            back = base + "/back"
            for folder in [trash + "/item", back] {
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            }
            identity = try #require(SafeRemover.identity(of: trash + "/item"))
        }

        func cleanup() {
            for folder in [trash, back] { chmod(folder, 0o755) }
            try? FileManager.default.removeItem(atPath: base)
        }
    }

    @Test func aRefusedMoveSaysWhatChangedMeanwhile() {
        #expect(TrashMove.moveFailure(errno: EEXIST) == .occupied)
        #expect(TrashMove.moveFailure(errno: ENOENT) == .gone)
        #expect(TrashMove.moveFailure(errno: EACCES) == .failed(errno: EACCES))
    }

    @Test func aTrashThatCannotBeOpenedIsAFailureWithItsErrno() throws {
        let f = try Folders()
        defer { f.cleanup() }
        chmod(f.trash, 0o000)
        #expect(throws: TrashMove.Failure.failed(errno: EACCES)) {
            try TrashMove.restore("item", expected: f.identity, trash: f.trash, to: f.back + "/item")
        }
        chmod(f.trash, 0o755)
        #expect(FileManager.default.fileExists(atPath: f.trash + "/item"))
    }

    @Test func aNameTheSystemCannotLookUpIsAFailureWithItsErrno() throws {
        let f = try Folders()
        defer { f.cleanup() }
        let long = String(repeating: "n", count: Int(NAME_MAX) + 1)
        #expect(throws: TrashMove.Failure.failed(errno: ENAMETOOLONG)) {
            try TrashMove.purge(long, expected: f.identity, trash: f.trash)
        }
    }

    @Test func aMoveIntoAFolderThatCannotBeWrittenLeavesTheItemInTheTrash() throws {
        let f = try Folders()
        defer { f.cleanup() }
        chmod(f.back, 0o555)
        #expect(throws: TrashMove.Failure.failed(errno: EACCES)) {
            try TrashMove.restore("item", expected: f.identity, trash: f.trash, to: f.back + "/item")
        }
        #expect(FileManager.default.fileExists(atPath: f.trash + "/item"))
        #expect(!FileManager.default.fileExists(atPath: f.back + "/item"))
    }
}
