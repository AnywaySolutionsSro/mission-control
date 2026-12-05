import Darwin
import Foundation
import MCProtocol

/// Asks this Mac's loopback about a TCP port.
public protocol LocalPortProbing: Sendable {
    /// Nothing listens on the port on 127.0.0.1 or ::1, so a forward may bind it and the
    /// browser's `localhost` cannot reach anything else.
    func isFree(_ port: Int) -> Bool
    /// Something accepts connections on 127.0.0.1:port.
    func accepts(_ port: Int) -> Bool
}

/// Probes with real sockets: a bind test and a connect test, each closed at once.
public struct LoopbackPortProbe: LocalPortProbing {
    /// Opens a TCP socket of an address family, or returns -1: `socket(2)`, unless a test
    /// stands in for it.
    private let makeSocket: @Sendable (Int32) -> Int32

    public init() {
        self.init(makeSocket: { socket($0, SOCK_STREAM, IPPROTO_TCP) })
    }

    init(makeSocket: @escaping @Sendable (Int32) -> Int32) {
        self.makeSocket = makeSocket
    }

    public func isFree(_ port: Int) -> Bool {
        canBind(port, family: AF_INET) && canBind(port, family: AF_INET6)
    }

    public func accepts(_ port: Int) -> Bool {
        withSocket(family: AF_INET) { fd in
            withAddress(port, family: AF_INET) { connect(fd, $0, $1) == 0 }
        }
    }

    /// No `SO_REUSEADDR`: a port held by any socket (listening or lingering) is not free.
    private func canBind(_ port: Int, family: Int32) -> Bool {
        withSocket(family: family) { fd in
            withAddress(port, family: family) { bind(fd, $0, $1) == 0 }
        }
    }

    private func withSocket(family: Int32, _ body: (Int32) -> Bool) -> Bool {
        let fd = makeSocket(family)
        guard fd >= 0 else { return false }
        defer { _ = close(fd) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        return body(fd)
    }

    private func withAddress(_ port: Int, family: Int32, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Bool) -> Bool {
        let networkPort = in_port_t(UInt16(port)).bigEndian
        if family == AF_INET {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = networkPort
            address.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
            return withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = networkPort
        address.sin6_addr = in6addr_loopback
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
    }
}

/// Picks the local end of a forward.
public enum PortSelector {
    /// Ports tried before giving up.
    public static let maxAttempts = 256

    /// `preferred` when it is free, else the next free port after it, wrapping from 65535 to
    /// 1024; never one in `taken`. Nil when `preferred` is invalid or nothing free is found.
    /// `exact` tries `preferred` alone (a sign-in callback must keep its port).
    public static func choose(preferred: Int, taken: Set<Int>, exact: Bool = false, isFree: (Int) -> Bool) -> Int? {
        guard SessionPort.isValid(port: preferred) else { return nil }
        let range = SessionPort.range
        for step in 0..<(exact ? 1 : maxAttempts) {
            let candidate = range.lowerBound + (preferred - range.lowerBound + step) % range.count
            if !taken.contains(candidate), isFree(candidate) { return candidate }
        }
        return nil
    }
}
