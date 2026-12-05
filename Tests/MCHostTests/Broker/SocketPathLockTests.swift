import Darwin
import Foundation
import Testing
@testable import MCHost

@Suite(.timeLimit(.minutes(1))) struct SocketPathLockTests {
    typealias F = OldJournals

    func socketPath(_ f: F, _ index: Int) -> String {
        f.root + "/" + OwnedCaches.socketName(of: F.id(index))
    }

    func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    @Test func aPathIsLockedByOneBrokerAtATime() throws {
        let f = try F()
        defer { f.cleanUp() }
        let socket = socketPath(f, 1)
        do {
            let held = try SocketPathLock.claim(socket: socket)
            #expect(throws: BrokerSocketError.alreadyRunning) { try SocketPathLock.claim(socket: socket, attempts: 2) }
            withExtendedLifetime(held) {}
        }
        // (A few tries: a child being spawned elsewhere may hold a copy of the lock for a moment.)
        #expect(throws: Never.self) { try SocketPathLock.claim(socket: socket, attempts: 20) }
        #expect(SocketPathLock.path(forSocket: socket) == f.root + "/." + OwnedCaches.socketName(of: F.id(1)) + ".lock")
    }

    @Test func housekeepingRemovesALockOnlyWhenNothingUsesIt() throws {
        let f = try F()
        defer { f.cleanUp() }
        // Free, and no socket: removed.
        let unused = socketPath(f, 1)
        _ = try SocketPathLock.claim(socket: unused)
        #expect(eventuallyFree(socket: unused))
        #expect(SocketPathLock.removeUnused(socket: unused))
        #expect(!exists(SocketPathLock.path(forSocket: unused)))
        #expect(!SocketPathLock.removeUnused(socket: unused))
        // Held by a broker: kept.
        let claimed = socketPath(f, 2)
        let held = try SocketPathLock.claim(socket: claimed)
        #expect(!SocketPathLock.removeUnused(socket: claimed))
        #expect(exists(SocketPathLock.path(forSocket: claimed)))
        withExtendedLifetime(held) {}
        // A socket is there: kept.
        let bound = socketPath(f, 3)
        _ = try SocketPathLock.claim(socket: bound)
        try f.socket(OwnedCaches.socketName(of: F.id(3)))
        #expect(!SocketPathLock.removeUnused(socket: bound))
        #expect(exists(SocketPathLock.path(forSocket: bound)))
        // Not a file of ours: left alone.
        let odd = socketPath(f, 4)
        #expect(mkfifo(SocketPathLock.path(forSocket: odd), 0o600) == 0)
        #expect(!SocketPathLock.removeUnused(socket: odd))
        #expect(exists(SocketPathLock.path(forSocket: odd)))
        #expect(throws: BrokerSocketError.occupied) { try SocketPathLock.claim(socket: odd) }
        #expect(throws: BrokerSocketError.invalidPath) { try SocketPathLock.claim(socket: "relative.sock") }
    }

    /// Housekeeping removes the lock file after a broker opened it and before it locked it.
    /// The broker must then hold the file the path names, so a third broker cannot lock a
    /// new file beside it.
    @Test func aBrokerThatLockedARemovedFileLocksTheOneThePathNames() throws {
        let f = try F()
        defer { f.cleanUp() }
        let socket = socketPath(f, 1)
        _ = try SocketPathLock.claim(socket: socket)
        var removals = 0
        let held = try SocketPathLock.claim(socket: socket) {
            // (A few tries: a child being spawned elsewhere may hold a copy of the first lock.)
            var tries = 0
            while removals == 0, tries < 20 {
                tries += 1
                if SocketPathLock.removeUnused(socket: socket) { removals += 1 } else { usleep(10_000) }
            }
        }
        #expect(removals == 1)
        #expect(exists(SocketPathLock.path(forSocket: socket)))
        #expect(throws: BrokerSocketError.alreadyRunning) { try SocketPathLock.claim(socket: socket, attempts: 2) }
        withExtendedLifetime(held) {}
    }

    @Test func aScanSweepsTheLocksNothingUses() throws {
        let f = try F()
        defer { f.cleanUp() }
        let unused = socketPath(f, 1)
        let held = socketPath(f, 2)
        let bound = socketPath(f, 3)
        _ = try SocketPathLock.claim(socket: unused)
        let holding = try SocketPathLock.claim(socket: held)
        _ = try SocketPathLock.claim(socket: bound)
        _ = try f.socket(OwnedCaches.socketName(of: F.id(3)), listening: true).map(close)
        let other = f.root + "/.not-a-lock"
        #expect(FileManager.default.createFile(atPath: other, contents: Data()))
        #expect(eventuallyFree(socket: unused) && eventuallyFree(socket: bound))
        _ = f.listed()
        #expect(!exists(SocketPathLock.path(forSocket: unused)))
        #expect(exists(SocketPathLock.path(forSocket: held)) && exists(SocketPathLock.path(forSocket: bound)) && exists(other))
        withExtendedLifetime(holding) {}
        #expect(SocketPathLock.socketNames(locked: [".a.sock.lock", ".abcdef012345.sock.lock", "abcdef012345.sock", ".abcdef012345.sock"])
            == ["abcdef012345.sock"])
    }
}
