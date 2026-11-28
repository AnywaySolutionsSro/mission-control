import Darwin
import Foundation
import Synchronization

/// A TCP listener on 127.0.0.1 only, never another address, that hands each accepted
/// connection to a handler on its own thread until stopped.
final class LoopbackListener: Sendable {
    static let backlog: Int32 = 16

    private struct State {
        var started = false
        var stopped = false
    }

    let port: Int
    private let fd: Int32
    /// Written once by `stop` to wake the accept thread.
    private let wake: (read: Int32, write: Int32)
    private let state = Mutex(State())

    private init(port: Int, fd: Int32, wake: (Int32, Int32)) {
        self.port = port
        self.fd = fd
        self.wake = wake
    }

    /// Listens on 127.0.0.1:`port`, or nil when the port cannot be bound. Without
    /// `SO_REUSEADDR`, so a port anything else holds is never shared.
    static func bind(port: Int) -> LoopbackListener? {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(clamping: port)).bigEndian
        address.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        var fds: [Int32] = [-1, -1]
        guard bound == 0, listen(fd, backlog) == 0, pipe(&fds) == 0 else {
            _ = close(fd)
            return nil
        }
        // Started ssh processes must not inherit the listener or the wake pipe.
        for descriptor in [fd, fds[0], fds[1]] { _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC) }
        return LoopbackListener(port: port, fd: fd, wake: (fds[0], fds[1]))
    }

    /// Accepts on a new thread, calling `handler` with each connection and closing it once
    /// the handler returns (a process it started keeps its own copy), until `stop`. At most
    /// once; a stopped listener does not start.
    func start(_ handler: @escaping @Sendable (Int32) -> Void) {
        let starts = state.withLock { state in
            defer { state.started = true }
            return !state.started && !state.stopped
        }
        guard starts else { return }
        Thread { [self] in
            acceptLoop(handler)
            closeAll()
        }.start()
    }

    /// Stops accepting and closes the listener. Safe to call more than once.
    func stop() {
        let wasStarted = state.withLock { state -> Bool? in
            guard !state.stopped else { return nil }
            state.stopped = true
            return state.started
        }
        switch wasStarted {
        case true?: _ = write(wake.write, "x", 1)
        case false?: closeAll()
        case nil: return
        }
    }

    private func acceptLoop(_ handler: @Sendable (Int32) -> Void) {
        var fds = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0), pollfd(fd: wake.read, events: Int16(POLLIN), revents: 0)]
        // Woken with only the listener ready, so `accept` does not block; a failed one
        // (the client already gone) is skipped.
        while poll(&fds, 2, -1) > 0, fds[1].revents == 0 {
            let connection = accept(fd, nil, nil)
            if connection >= 0 {
                _ = fcntl(connection, F_SETFD, FD_CLOEXEC)
                var on: Int32 = 1
                setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                handler(connection)
                _ = close(connection)
            }
        }
    }

    private func closeAll() {
        for descriptor in [fd, wake.read, wake.write] { _ = close(descriptor) }
    }
}
