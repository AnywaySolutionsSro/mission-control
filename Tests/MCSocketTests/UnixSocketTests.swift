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
    options: UnixSocketServer.Options = UnixSocketServer.Options(),
    handler: @escaping UnixSocketServer.Handler = echo,
    _ body: (UnixSocketServer) async throws -> Void
) async throws {
    let server = try UnixSocketServer(path: path, options: options, handler: handler)
    try server.start()
    defer {
        server.stop()
        try? FileManager.default.removeItem(atPath: directory(of: path))
    }
    try await body(server)
}

/// Waits until `condition` holds, failing after about two seconds.
private func eventually(_ condition: @Sendable () async -> Bool) async throws {
    // Bounded by polls (at least a minute of sleeping), so a busy machine gets longer.
    for _ in 0..<6_000 {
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

    @Test func rejectsAnExistingDirectoryThatIsNot0700() throws {
        let path = freshSocketPath()
        let dir = directory(of: path)
        try FileManager.default.createDirectory(
            atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let server = try UnixSocketServer(path: path) { _ in }
        #expect(throws: SocketError.insecureDirectory(dir)) { try server.start() }
        // Someone else's directory permissions are never changed.
        #expect(mode(of: dir) == 0o755)
    }

    @Test func acceptsAnExisting0700Directory() async throws {
        let path = freshSocketPath()
        try FileManager.default.createDirectory(atPath: directory(of: path), withIntermediateDirectories: true)
        #expect(chmod(directory(of: path), 0o700) == 0)
        try await withServer(path: path) { server in
            #expect(mode(of: directory(of: server.path)) == 0o700)
        }
    }

    @Test func rejectsADirectoryThatCannotBeCreated() throws {
        let file = NSTemporaryDirectory() + "mc-" + UUID().uuidString.prefix(8)
        try Data().write(to: URL(fileURLWithPath: file))
        defer { try? FileManager.default.removeItem(atPath: file) }
        let server = try UnixSocketServer(path: file + "/sub/t.sock") { _ in }
        #expect(throws: SocketError.insecureDirectory(file + "/sub")) { try server.start() }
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
            atPath: directory(of: path), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // A socket file left behind by a crashed server. It is bound but never listens: a
        // closed listener still answers while another test's child is being spawned, because
        // `posix_spawn` holds a copy of every descriptor until the exec is done.
        let stale = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(stale >= 0)
        #expect(try SocketAddress(path: path).withSockaddr { Darwin.bind(stale, $0, $1) } == 0)
        close(stale)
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
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try Data("keep me".utf8).write(to: URL(fileURLWithPath: path))

        let server = try UnixSocketServer(path: path) { _ in }
        #expect(throws: SocketError.pathOccupied(path)) { try server.start() }
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("keep me".utf8))
    }

    @Test func handlesManyConcurrentConnections() async throws {
        // Above the default cap of 64, so the cap is raised for this test.
        try await withServer(options: .init(maxConnections: 128)) { server in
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
        try await withServer(options: .init(peerCheck: { _ in false }), handler: { _ in await recorder.called() }) { server in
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
                _ = try UnixSocketClient.connect(path: server.path, sendTimeout: nil, peerCheck: { _ in false })
            }
        }
    }
}

// MARK: - Hardening

/// An accept function that replays scripted results before falling back to `accept(2)`.
private final class AcceptScript: Sendable {
    private let script: Mutex<[(fd: Int32, code: Int32)]>
    private let count = Mutex(0)

    init(_ script: [(fd: Int32, code: Int32)]) {
        self.script = Mutex(script)
    }

    var calls: Int { count.withLock { $0 } }

    var accept: UnixSocketServer.Acceptor {
        { [self] fd in
            count.withLock { $0 += 1 }
            if let next = script.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { return next }
            return UnixSocketServer.systemAccept(fd)
        }
    }
}

@Suite struct UnixSocketServerHardeningTests {
    @Test func refusesToReplaceALiveSocket() async throws {
        try await withServer { live in
            let second = try UnixSocketServer(path: live.path) { _ in }
            #expect(throws: SocketError.alreadyRunning) { try second.start() }
            second.stop()
            let client = try await UnixSocketClient.connect(path: live.path)
            try await client.write(line("still"))
            #expect(try await client.readLine() == Data("still".utf8))
            await client.close()
        }
    }

    @Test func staleProbeOutcomes() throws {
        #expect(throws: SocketError.alreadyRunning) { try UnixSocketServer.checkStaleProbe(0) }
        try UnixSocketServer.checkStaleProbe(ECONNREFUSED)
        try UnixSocketServer.checkStaleProbe(ENOENT)
        #expect(throws: SocketError.system(call: "connect", code: EACCES)) {
            try UnixSocketServer.checkStaleProbe(EACCES)
        }
    }

    @Test func stopLeavesASocketThatReplacedOurs() throws {
        let path = freshSocketPath()
        let server = try UnixSocketServer(path: path) { _ in }
        defer { try? FileManager.default.removeItem(atPath: directory(of: path)) }
        try server.start()
        #expect(unlink(path) == 0)
        _ = try UnixSocketServer.bindListener(SocketAddress(path: path))
        server.stop()
        #expect(FileManager.default.fileExists(atPath: path))
    }

    @Test func reclaimsAnIdleClient() async throws {
        let recorder = Recorder()
        let handler: UnixSocketServer.Handler = { connection in
            do { _ = try await connection.readLine() } catch { await recorder.record(error) }
        }
        try await withServer(options: .init(idleTimeout: .milliseconds(200)), handler: handler) { server in
            let client = try await UnixSocketClient.connect(path: server.path)
            let started = ContinuousClock.now
            #expect(try await client.readLine() == nil)
            #expect(ContinuousClock.now - started < .seconds(5))
            try await eventually { await recorder.errors.count == 1 }
            #expect(await recorder.errors.first as? SocketError == .timedOut)
            try await eventually { server.connectionCount == 0 }
        }
    }

    @Test func idleTimeoutDoesNotLimitAHandlerThatHasReadItsLine() async throws {
        let slow: UnixSocketServer.Handler = { connection in
            guard let request = try? await connection.readLine() else { return }
            try? await Task.sleep(for: .milliseconds(600))
            try? await connection.write(request + Data("\n".utf8))
        }
        try await withServer(options: .init(idleTimeout: .milliseconds(200)), handler: slow) { server in
            let client = try await UnixSocketClient.connect(path: server.path)
            try await client.write(line("wait"))
            #expect(try await client.readLine() == Data("wait".utf8))
            await client.close()
        }
    }

    @Test func refusesConnectionsAboveTheCap() async throws {
        #expect(UnixSocketServer.Options().maxConnections == 64)
        let hold: UnixSocketServer.Handler = { connection in _ = try? await connection.readLine() }
        try await withServer(options: .init(idleTimeout: nil), handler: hold) { server in
            var clients: [LineConnection] = []
            for _ in 0..<64 {
                clients.append(try await UnixSocketClient.connect(path: server.path))
            }
            try await eventually { server.connectionCount == 64 }
            let extra = try await UnixSocketClient.connect(path: server.path)
            #expect(try await extra.readLine() == nil)
            #expect(server.connectionCount == 64)
            for client in clients { await client.close() }
            try await eventually { server.connectionCount == 0 }
        }
    }

    @Test func backsOffWhenAcceptFails() async throws {
        let script = AcceptScript([(-1, EINTR), (999_999, 0), (-1, EMFILE)])
        let options = UnixSocketServer.Options(acceptor: script.accept, acceptBackoff: .milliseconds(300))
        try await withServer(options: options) { server in
            let started = ContinuousClock.now
            let client = try await UnixSocketClient.connect(path: server.path)
            try await client.write(line("after"))
            #expect(try await client.readLine() == Data("after".utf8))
            #expect(ContinuousClock.now - started >= .milliseconds(300))
            // No busy loop while the source is suspended.
            #expect(script.calls < 10)
            await client.close()
        }
    }

    /// F3: a fire-and-forget peer that writes its line and closes before the server
    /// configures the accepted socket (setsockopt then fails with EINVAL) is still read.
    @Test func readsAPeerThatClosedBeforeTheSocketWasConfigured() async throws {
        let peerGone = DispatchSemaphore(value: 0)
        let first = Mutex(true)
        // Only the first accept waits: the loop calls the acceptor again until EAGAIN.
        let acceptor: UnixSocketServer.Acceptor = { fd in
            if first.withLock({ $0 }) {
                peerGone.wait()
                first.withLock { $0 = false }
            }
            return UnixSocketServer.systemAccept(fd)
        }
        let received = Mutex<[Data]>([])
        let handler: UnixSocketServer.Handler = { connection in
            if let line = try? await connection.readLine() {
                received.withLock { $0.append(line) }
            }
        }
        try await withServer(options: .init(acceptor: acceptor), handler: handler) { server in
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            let address = try SocketAddress(path: server.path)
            let connected = address.withSockaddr { Darwin.connect(fd, $0, $1) }
            #expect(connected == 0)
            let bytes = Array(line("fire-and-forget"))
            #expect(write(fd, bytes, bytes.count) == bytes.count)
            close(fd)
            peerGone.signal()
            try await eventually { received.withLock { $0 } == [Data("fire-and-forget".utf8)] }
        }
    }

    @Test func onlyAClosedPeerIsToleratedAndOnlyWhenAsked() throws {
        var pair: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        close(pair[1])
        let handle = try SocketHandle.adopt(pair[0], call: "socketpair", receiveTimeout: .seconds(1), toleratesClosedPeer: true)
        for code in [EINVAL, ECONNRESET] {
            errno = code
            try handle.checkOption(-1, toleratesClosedPeer: true)
            errno = code
            #expect(throws: SocketError.system(call: "setsockopt", code: code)) {
                try handle.checkOption(-1, toleratesClosedPeer: false)
            }
        }
        errno = EBADF
        #expect(throws: SocketError.system(call: "setsockopt", code: EBADF)) {
            try handle.checkOption(-1, toleratesClosedPeer: true)
        }
        try handle.checkOption(0, toleratesClosedPeer: false)
        // A descriptor that is not a socket still fails to adopt.
        var pipeEnds: [Int32] = [0, 0]
        #expect(pipe(&pipeEnds) == 0)
        close(pipeEnds[1])
        #expect(throws: SocketError.system(call: "setsockopt", code: ENOTSOCK)) {
            _ = try SocketHandle.adopt(pipeEnds[0], call: "pipe", toleratesClosedPeer: true)
        }
    }

    @Test func sendTimeoutBoundsAWriteToAPeerThatNeverReads() async throws {
        let sleeper: UnixSocketServer.Handler = { _ in try? await Task.sleep(for: .seconds(3)) }
        try await withServer(options: .init(idleTimeout: nil), handler: sleeper) { server in
            let client = try await UnixSocketClient.connect(path: server.path, sendTimeout: .milliseconds(200))
            let chunk = Data(count: 512 * 1024)
            await #expect(throws: SocketError.timedOut) {
                for _ in 0..<64 { try await client.write(chunk) }
            }
            await client.close()
        }
    }
}

@Suite struct SocketIOTests {
    @Test func retriesInterruptedCalls() {
        var results: [(Int, Int32)] = [(-1, EINTR), (-1, EINTR), (5, 0)]
        let outcome = SocketIO.retryingInterrupts {
            let next = results.removeFirst()
            errno = next.1
            return next.0
        }
        #expect(outcome.result == 5)
        #expect(results.isEmpty)
    }

    @Test func returnsOtherFailuresWithTheirErrno() {
        let outcome = SocketIO.retryingInterrupts {
            errno = EBADF
            return -1
        }
        #expect(outcome.result == -1)
        #expect(outcome.code == EBADF)
    }

    @Test func writeAllLoopsOverPartialWrites() {
        var offsets: [Int] = []
        let error = SocketIO.writeAll(count: 10) { offset, remaining in
            offsets.append(offset)
            return min(4, remaining)
        }
        #expect(error == nil)
        #expect(offsets == [0, 4, 8])
    }

    @Test func writeAllReportsAStalledWrite() {
        #expect(SocketIO.writeAll(count: 3) { _, _ in 0 } == .writeStalled)
    }

    @Test func writeAllReportsFailures() {
        let error = SocketIO.writeAll(count: 3) { _, _ in
            errno = EPIPE
            return -1
        }
        #expect(error == .system(call: "write", code: EPIPE))
    }

    @Test func timeoutsMapToTimedOut() {
        #expect(SocketIO.error(call: "read", code: EAGAIN) == .timedOut)
        #expect(SocketIO.error(call: "read", code: EBADF) == .system(call: "read", code: EBADF))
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

    @Test func readErrorThrowsAndClosesTheConnection() async throws {
        let connection = LineConnection(handle: SocketHandle(fd: -1))
        await #expect(throws: SocketError.system(call: "read", code: EBADF)) {
            _ = try await connection.readLine()
        }
        await #expect(throws: SocketError.closed) { try await connection.write(line("x")) }
    }

    @Test func writeErrorOnABadDescriptorThrows() async throws {
        let connection = LineConnection(handle: SocketHandle(fd: -1))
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
        #expect(PeerCredentials.pid(of: -1) == nil)
    }

    /// Both ends of a socket pair belong to this process: the kernel names it as the peer.
    @Test func thePeerOfASocketIsNamedByItsProcessAndExecutable() throws {
        var pair: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer { pair.forEach { close($0) } }
        #expect(PeerCredentials.pid(of: pair[0]) == getpid())
        let own = try #require(ProcessIdentity.executable(of: getpid()))
        #expect(own.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: own))
        #expect(ProcessIdentity.executable(of: Int32.max) == nil)
    }

    @Test func peerCredentialsOfASocketPairIsUs() {
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer { close(fds[0]); close(fds[1]) }
        #expect(PeerCredentials.uid(of: fds[0]) == getuid())
        #expect(PeerCredentials.isSameUser(fds[1]))
    }
}
