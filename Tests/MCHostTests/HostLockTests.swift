import Darwin
import Foundation
import Testing
@testable import MCHost

@Suite struct HostLockTests {
    private func withFolder(_ body: (URL) throws -> Void) throws {
        let folder = URL(fileURLWithPath: realTemporaryDirectory())
            .appendingPathComponent("mc-lock-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try body(folder)
    }

    @Test func aSecondHolderIsRefusedUntilTheFirstIsReleased() throws {
        try withFolder { folder in
            let url = folder.appendingPathComponent("host.lock")
            var first: HostLock? = try HostLock.acquire(at: url)
            #expect(first != nil)
            #expect(throws: HostLockError.alreadyRunning) { _ = try HostLock.acquire(at: url) }
            var info = stat()
            #expect(lstat(url.path, &info) == 0 && info.st_mode & 0o777 == 0o600)
            first = nil
            // Released on close. Another test's process start forks this process, and the
            // child holds a copy of the descriptor (so the lock) until it execs: retry briefly.
            var again: HostLock?
            for _ in 0..<100 where again == nil {
                again = try? HostLock.acquire(at: url)
                if again == nil { usleep(10_000) }
            }
            #expect(again != nil)
        }
    }

    @Test func aSymlinkIsNeverFollowed() throws {
        try withFolder { folder in
            let url = folder.appendingPathComponent("host.lock")
            let target = folder.appendingPathComponent("elsewhere")
            try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: target.path)
            #expect(throws: HostLockError.failed("cannot open \(url.path)")) { _ = try HostLock.acquire(at: url) }
            #expect(!FileManager.default.fileExists(atPath: target.path))
        }
    }

    @Test func somethingOtherThanAFileIsRefused() throws {
        try withFolder { folder in
            let url = folder.appendingPathComponent("host.lock")
            #expect(mkfifo(url.path, 0o600) == 0)
            #expect(throws: HostLockError.failed("\(url.path) is not a regular file owned by this user")) {
                _ = try HostLock.acquire(at: url)
            }
        }
    }

    @Test func lockFailuresAreClassified() {
        #expect(HostLock.lockFailure(EWOULDBLOCK, path: "/x") == .alreadyRunning)
        #expect(HostLock.lockFailure(ENOLCK, path: "/x") == .failed("cannot lock /x"))
    }

    @Test func theLockLivesInTheHostFolder() {
        #expect(HostPaths(root: URL(fileURLWithPath: "/r")).lock.path == "/r/host.lock")
    }
}
