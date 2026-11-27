import Darwin
import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCSocket

// MARK: - Helpers

/// A fresh socket path in a directory that does not exist yet. Kept short for `sun_path`.
private func freshSocketPath() -> String {
    let dir = NSTemporaryDirectory() + "mc-" + UUID().uuidString.prefix(8)
    return dir + "/t.sock"
}

private func directory(of path: String) -> String {
    (path as NSString).deletingLastPathComponent
}

private func mode(of path: String) -> mode_t {
    var info = stat()
    #expect(lstat(path, &info) == 0)
    return info.st_mode & 0o777
}

private func line(_ text: String) -> Data {
    Data((text + "\n").utf8)
}

/// Echoes every line back until the peer closes or sends an invalid line.
private let echo: UnixSocketServer.Handler = { connection in
    while let received = try? await connection.readLine() {
        try? await connection.write(received + Data("\n".utf8))
    }
}

/// Records what handlers observed, for assertions after the fact.
private actor Recorder {
    private(set) var errors: [Error] = []
    private(set) var calls = 0

    func record(_ error: Error) { errors.append(error) }
    func called() { calls += 1 }
}

private func withServer(
    path: String = freshSocketPath(),
    peerCheck: @escaping @Sendable (Int32) -> Bool = PeerCredentials.isSameUser,
    handler: @escaping UnixSocketServer.Handler = echo,
    _ body: (UnixSocketServer) async throws -> Void
) async throws {
    let server = try UnixSocketServer(path: path, peerCheck: peerCheck, handler: handler)
    try server.start()
    defer {
        server.stop()
        try? FileManager.default.removeItem(atPath: directory(of: path))
    }
    try await body(server)
}

/// Waits until `condition` holds, failing after about two seconds.
private func eventually(_ condition: @Sendable () async -> Bool) async throws {
    for _ in 0..<200 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("condition never became true")
}

// MARK: - Server and client

@Suite struct UnixSocketServerTests {
    @Test func echoRoundTrip() async throws {
        try await withServer { server in
            let client = try await UnixSocketClient.connect(path: server.path)
            try await client.write(line("hello"))
            try await client.write(line("world"))
            #expect(try await client.readLine() == Data("hello".utf8))
            #expect(try await client.readLine() == Data("world".utf8))
            await client.close()
        }
    }

    @Test func createsSocket0600InDirectory0700() async throws {
        try await withServer { server in
            #expect(mode(of: server.path) == 0o600)
            #expect(mode(of: directory(of: server.path)) == 0o700)
            var info = stat()
            #expect(lstat(server.path, &info) == 0)
            #expect(info.st_mode & S_IFMT == S_IFSOCK)
        }
    }

    @Test func tightensAnExistingDirectoryTo0700() async throws {
        let path = freshSocketPath()
        try FileManager.default.createDirectory(
            atPath: directory(of: path),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )
        try await withServer(path: path) { server in
            #expect(mode(of: directory(of: server.path)) == 0o700)
        }
    }

    @Test func overCapLineClosesTheConnection() async throws {
        let recorder = Recorder()
        let handler: UnixSocketServer.Handler = { connection in
            do {
                _ = try await connection.readLine()
            } catch {
                await recorder.record(error)
            }
        }
        try await withServer(handler: handler) { server in
            let client = try await UnixSocketClient.connect(path: server.path)
            let chunk = Data(repeating: UInt8(ascii: "a"), count: LineCodec.maxLineBytes / 2 + 1)
            let writer = Task {
                // The server closes mid-stream, so these writes may fail; that is expected.
                try? await client.write(chunk)
                try? await client.write(chunk)
                try? await client.write(line(""))
            }
            try await eventually { await recorder.errors.count == 1 }
            let error = try #require(await recorder.errors.first as? LineCodecError)
            #expect(error == .tooLarge)
            // The server side is closed: the client sees end of stream (or a reset), never a line.
            let reply = try? await client.readLine()
            #expect(reply == nil)
            await writer.value
            await client.close()
        }
    }

    @Test func acceptsALineExactlyAtTheCap() async throws {
        try await withServer { server in
            let client = try await UnixSocketClient.connect(path: server.path)
            let body = Data(repeating: UInt8(ascii: "b"), count: LineCodec.maxLineBytes - 1)
            let writer = Task { try await client.write(body + Data("\n".utf8)) }
            #expect(try await client.readLine() == body)
            try await writer.value
            await client.close()
        }
    }

    @Test func replacesAStaleSocket() async throws {
        let path = freshSocketPath()
        try FileManager.default.createDirectory(
            atPath: directory(of: path), withIntermediateDirectories: true)
        // A socket file left behind by a crashed server: bound, then closed without unlinking.
        _ = try UnixSocketServer.bindListener(SocketAddress(path: path))
        var info = stat()
        #expect(lstat(path, &info) == 0)
        #expect(info.st_mode & S_IFMT == S_IFSOCK)

        try await withServer(path: path) { server in
            let client = try await UnixSocketClient.connect(path: server.path)
            try await client.write(line("ping"))
            #expect(try await client.readLine() == Data("ping".utf8))
            await client.close()
        }
    }

    @Test func refusesToDeleteANonSocketFile() throws {
        let path = freshSocketPath()
        let dir = directory(of: path)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try Data("keep me".utf8).write(to: URL(fileURLWithPath: path))

        let server = try UnixSocketServer(path: path) { _ in }
        #expect(throws: SocketError.pathOccupied(path)) { try server.start() }
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("keep me".utf8))
    }

    @Test func handlesManyConcurrentConnections() async throws {
        try await withServer { server in
            let path = server.path
            let replies = try await withThrowingTaskGroup(of: Bool.self) { group in
                for index in 0..<100 {
                    group.addTask {
                        let client = try await UnixSocketClient.connect(path: path)
                        try await client.write(line("n\(index)"))
                        let reply = try await client.readLine()
                        await client.close()
                        return reply == Data("n\(index)".utf8)
                    }
                }
                return try await group.reduce(into: [Bool]()) { $0.append($1) }
            }
            #expect(replies.count == 100)
            #expect(replies.allSatisfy { $0 })
        }
    }

    @Test func rejectsPeersThatFailTheCredentialCheck() async throws {
        let recorder = Recorder()
        try await withServer(peerCheck: { _ in false }, handler: { _ in await recorder.called() }) { server in
            let client = try await UnixSocketClient.connect(path: server.path)
            #expect(try await client.readLine() == nil)
            await client.close()
        }
        #expect(await recorder.calls == 0)
    }

    @Test func stopClosesOpenConnectionsAndRemovesTheSocket() async throws {
        let path = freshSocketPath()
        let server = try UnixSocketServer(path: path, handler: echo)
        defer { try? FileManager.default.removeItem(atPath: directory(of: path)) }
        try server.start()
        let client = try await UnixSocketClient.connect(path: path)
        try await client.write(line("up"))
        #expect(try await client.readLine() == Data("up".utf8))

        server.stop()
        #expect(try await client.readLine() == nil)
        #expect(!FileManager.default.fileExists(atPath: path))
        server.stop()
    }

    @Test func startTwiceThrows() async throws {
        try await withServer { server in
            #expect(throws: SocketError.alreadyStarted) { try server.start() }
        }
    }

    @Test func startAfterStopThrows() throws {
        let path = freshSocketPath()
        let server = try UnixSocketServer(path: path) { _ in }
        defer { try? FileManager.default.removeItem(atPath: directory(of: path)) }
        server.stop()
        #expect(throws: SocketError.alreadyStarted) { try server.start() }
    }

    @Test func rejectsAParentThatIsAFile() throws {
        let file = NSTemporaryDirectory() + "mc-" + UUID().uuidString.prefix(8)
        try Data().write(to: URL(fileURLWithPath: file))
        defer { try? FileManager.default.removeItem(atPath: file) }
        let server = try UnixSocketServer(path: file + "/t.sock") { _ in }
        #expect(throws: SocketError.insecureDirectory(file)) { try server.start() }
    }

    @Test func rejectsAParentOwnedBySomeoneElse() throws {
        let server = try UnixSocketServer(path: "/mc-test.sock") { _ in }
        #expect(throws: SocketError.insecureDirectory("/")) { try server.start() }
    }

    @Test func rejectsPathsLongerThanSunPath() {
        let longest = "/" + String(repeating: "a", count: SocketAddress.maxPathBytes - 1)
        #expect(SocketAddress.maxPathBytes == 103)
        #expect(throws: Never.self) { try SocketAddress(path: longest) }
        #expect(throws: SocketError.pathTooLong(maxBytes: 103)) {
            try UnixSocketServer(path: longest + "a") { _ in }
        }
    }

    @Test(arguments: ["", "relative.sock", "/bad\u{0}path.sock"])
    func rejectsInvalidPaths(_ path: String) {
        #expect(throws: SocketError.invalidPath) { try UnixSocketServer(path: path) { _ in } }
    }
}

@Suite struct UnixSocketClientTests {
    @Test func connectFailsWithoutAServer() async {
        await #expect(throws: SocketError.self) {
            _ = try await UnixSocketClient.connect(path: freshSocketPath())
        }
    }

    @Test func connectRejectsAPathThatIsTooLong() async {
        let path = "/" + String(repeating: "a", count: 200)
        await #expect(throws: SocketError.pathTooLong(maxBytes: 103)) {
            _ = try await UnixSocketClient.connect(path: path)
        }
    }

    @Test func connectRejectsAServerThatFailsTheCredentialCheck() async throws {
        try await withServer { server in
            #expect(throws: SocketError.peerRejected) {
                _ = try UnixSocketClient.connect(path: server.path, peerCheck: { _ in false })
            }
        }
    }
}

// MARK: - LineConnection

@Suite struct LineConnectionTests {
    private func pair() throws -> (LineConnection, LineConnection) {
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let left = try SocketHandle.adopt(fds[0], call: "socketpair")
        let right = try SocketHandle.adopt(fds[1], call: "socketpair")
        return (LineConnection(handle: left), LineConnection(handle: right))
    }

    @Test func readsSeveralLinesFromOneWrite() async throws {
        let (a, b) = try pair()
        try await a.write(Data("one\ntwo\n".utf8))
        #expect(try await b.readLine() == Data("one".utf8))
        #expect(try await b.readLine() == Data("two".utf8))
    }

    @Test func discardsAPartialLineAtEndOfStream() async throws {
        let (a, b) = try pair()
        try await a.write(Data("partial".utf8))
        await a.close()
        #expect(try await b.readLine() == nil)
    }

    @Test func readAfterCloseReturnsNil() async throws {
        let (a, b) = try pair()
        try await a.write(line("buffered"))
        await b.close()
        await b.close()
        #expect(try await b.readLine() == nil)
    }

    @Test func writeAfterCloseThrows() async throws {
        let (a, _) = try pair()
        await a.close()
        await #expect(throws: SocketError.closed) { try await a.write(line("x")) }
    }

    @Test func writeAboveTheCapThrows() async throws {
        let (a, _) = try pair()
        let big = Data(count: LineCodec.maxLineBytes + 1)
        await #expect(throws: LineCodecError.tooLarge) { try await a.write(big) }
    }

    @Test func writeToAClosedPeerThrowsInsteadOfRaisingSIGPIPE() async throws {
        // Discarding the peer releases its handle, which closes its descriptor.
        let (a, _) = try pair()
        await #expect(throws: SocketError.self) {
            for _ in 0..<64 { try await a.write(Data(count: 65_536)) }
        }
    }

    @Test func closeWakesAPendingRead() async throws {
        let (a, _) = try pair()
        let reader = Task { try await a.readLine() }
        try await Task.sleep(for: .milliseconds(50))
        await a.close()
        #expect(try await reader.value == nil)
    }

    @Test func readAndWriteErrorsOnABadDescriptorThrow() async throws {
        let connection = LineConnection(handle: SocketHandle(fd: -1))
        await #expect(throws: SocketError.system(call: "read", code: EBADF)) {
            _ = try await connection.readLine()
        }
        await #expect(throws: SocketError.system(call: "write", code: EBADF)) {
            try await connection.write(line("x"))
        }
    }
}

// MARK: - Pure helpers

@Suite struct LineSplitterTests {
    @Test func returnsNilWithoutANewline() throws {
        #expect(try LineSplitter.next(in: Data("abc".utf8), maxLineBytes: 8) == nil)
    }

    @Test func splitsTheFirstLine() throws {
        let split = try #require(try LineSplitter.next(in: Data("ab\ncd\n".utf8), maxLineBytes: 8))
        #expect(split.line == Data("ab".utf8))
        #expect(split.rest == Data("cd\n".utf8))
    }

    @Test func handlesSlicesWithANonZeroStartIndex() throws {
        let buffer = Data("xxab\ncd".utf8).dropFirst(2)
        let split = try #require(try LineSplitter.next(in: buffer, maxLineBytes: 8))
        #expect(split.line == Data("ab".utf8))
        #expect(split.rest == Data("cd".utf8))
        #expect(split.rest.startIndex == 0)
    }

    @Test func acceptsALineWhoseNewlineReachesTheCap() throws {
        let split = try LineSplitter.next(in: Data("abc\n".utf8), maxLineBytes: 4)
        #expect(split?.line == Data("abc".utf8))
    }

    @Test func rejectsATerminatedLineAboveTheCap() {
        #expect(throws: LineCodecError.tooLarge) {
            try LineSplitter.next(in: Data("abcd\n".utf8), maxLineBytes: 4)
        }
    }

    @Test func rejectsAnUnterminatedBufferAtTheCap() throws {
        #expect(try LineSplitter.next(in: Data("abc".utf8), maxLineBytes: 4) == nil)
        #expect(throws: LineCodecError.tooLarge) {
            try LineSplitter.next(in: Data("abcd".utf8), maxLineBytes: 4)
        }
    }
}

@Suite struct PosixTests {
    @Test func checkPassesNonNegativeResults() throws {
        #expect(try Posix.check(3, "x") == 3)
    }

    @Test func checkThrowsWithErrno() {
        errno = ENOENT
        #expect(throws: SocketError.system(call: "x", code: ENOENT)) { try Posix.check(-1, "x") }
    }

    @Test func adoptRejectsAFailedDescriptor() {
        errno = EMFILE
        #expect(throws: SocketError.system(call: "socket", code: EMFILE)) {
            _ = try SocketHandle.adopt(-1, call: "socket")
        }
    }

    @Test func peerCredentialsOfABadDescriptorIsNil() {
        #expect(PeerCredentials.uid(of: -1) == nil)
        #expect(!PeerCredentials.isSameUser(-1))
    }

    @Test func peerCredentialsOfASocketPairIsUs() {
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer { close(fds[0]); close(fds[1]) }
        #expect(PeerCredentials.uid(of: fds[0]) == getuid())
        #expect(PeerCredentials.isSameUser(fds[1]))
    }
}
