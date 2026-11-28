import Darwin
import Foundation
import MCProtocol
import Synchronization
@testable import MCRelayKit

/// A loopback TCP server on an ephemeral port. Each connection is served on its own thread
/// by `behaviour`: `.echo` writes back what it reads until the peer half-closes, then
/// closes; `.greetAndClose` writes a line and closes; `.silent` reads and never answers.
final class LoopbackServer: Sendable {
    enum Behaviour: Sendable {
        case echo, greetAndClose(String), silent
    }

    let port: Int
    private let listener: Int32

    init(ipv6: Bool = false, behaviour: Behaviour = .echo) throws {
        signal(SIGPIPE, SIG_IGN)
        let family = ipv6 ? AF_INET6 : AF_INET
        let fd = socket(family, SOCK_STREAM, IPPROTO_TCP)
        var bound: Int32
        if ipv6 {
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_addr = in6addr_loopback
            bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            }
        } else {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
            bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
        guard bound == 0, listen(fd, 64) == 0 else { throw POSIXError(.EADDRINUSE) }
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        let networkPort = withUnsafePointer(to: &storage) { pointer in
            ipv6
                ? pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_port }
                : pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_port }
        }
        port = Int(UInt16(bigEndian: networkPort))
        listener = fd
        Thread.detachNewThread {
            while case let connection = accept(fd, nil, nil), connection >= 0 {
                Thread.detachNewThread { Self.serve(connection, behaviour) }
            }
        }
    }

    /// Ends with `close`: on macOS a `shutdown` after the peer's own half-close sends no FIN.
    private static func serve(_ fd: Int32, _ behaviour: Behaviour) {
        defer { close(fd) }
        var buffer = [UInt8](repeating: 0, count: 4096)
        switch behaviour {
        case .echo:
            while case let count = read(fd, &buffer, buffer.count), count > 0 {
                _ = buffer.withUnsafeBytes { write(fd, $0.baseAddress, count) }
            }
        case .greetAndClose(let text):
            _ = text.withCString { write(fd, $0, strlen($0)) }
        case .silent:
            // Until the relay hangs up.
            while read(fd, &buffer, buffer.count) > 0 {}
        }
    }

    func stop() {
        // The shutdown ends the accept loop; the close is what makes the port refuse.
        shutdown(listener, SHUT_RDWR)
        close(listener)
    }
}

/// Stands in for the host's control socket in forward mode: accepts one connection, reads
/// the relay's two lines, answers `reply` (nothing when nil), then holds the connection
/// open until `hangUp`.
final class ForwardHost: Sendable {
    let path: String
    private let listener: Int32
    private let received = Mutex("")
    private let connection = Mutex<Int32>(-1)

    init(reply: String?) throws {
        signal(SIGPIPE, SIG_IGN)
        path = NSTemporaryDirectory() + "mcf-" + UUID().uuidString.prefix(8) + ".sock"
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(listener, 1) == 0 else { throw POSIXError(.EADDRINUSE) }
        let fd = listener
        Thread.detachNewThread { [self] in
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            connection.withLock { $0 = client }
            var byte: UInt8 = 0
            while received.withLock({ $0.filter { $0 == "\n" }.count }) < 2, read(client, &byte, 1) == 1 {
                received.withLock { $0.append(Character(UnicodeScalar(byte))) }
            }
            if let reply { _ = reply.withCString { write(client, $0, strlen($0)) } }
        }
    }

    static func allowing(_ port: Int, at address: ListenAddress?) throws -> ForwardHost {
        let line = String(decoding: try LineCodec.encode(ServerMessage.forwardAuthorized(port: port, address: address)), as: UTF8.self)
        return try ForwardHost(reply: line)
    }

    var lines: [String] { received.withLock { $0 }.split(separator: "\n").map(String.init) }

    func hangUp() {
        let fd = connection.withLock { $0 }
        if fd >= 0 { shutdown(fd, SHUT_RDWR) }
    }

    func stop() {
        hangUp()
        // Never closed: a serving thread may still be about to accept on this descriptor, and
        // a number reused by another test's socket would hand it that test's connection.
        unlink(path)
    }
}

/// Runs a blocking call off the test's executor.
func offThread<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        Thread.detachNewThread { continuation.resume(returning: body()) }
    }
}
