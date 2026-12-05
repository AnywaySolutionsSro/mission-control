import Darwin
import Foundation
import MCProtocol

/// `mc-relay`'s forward mode (P2): one TCP connection from the laptop to one Studio port.
///
/// The relay first asks the host, over the control socket, whether a live session listens
/// on the port (`authorizeForward`); only then does it connect, and only to the Studio's
/// loopback. The control connection stays open for the life of the forward: it is the
/// host's lease (`PortWatcher.maxForwards`), and the forward ends when the host goes away.
public enum RelayForward {
    /// Timing for one forward, in milliseconds (`poll`'s unit).
    public struct Limits: Sendable, Equatable {
        /// A forward with no traffic either way for this long ends.
        public var idleTimeoutMs: Int32
        /// How long the host has to answer `authorizeForward`.
        public var authorizationTimeoutMs: Int32

        public init(idleTimeoutMs: Int32 = 15 * 60 * 1000, authorizationTimeoutMs: Int32 = 10 * 1000) {
            self.idleTimeoutMs = idleTimeoutMs
            self.authorizationTimeoutMs = authorizationTimeoutMs
        }
    }

    /// The host's answer is one short line; anything longer is not an answer.
    static let maxReplyBytes = 4096

    /// Sends `hello` and `authorizeForward(port)` on `control`, then reads one line. The
    /// address to connect to, or nil when the host refuses, says something else, or does
    /// not answer within `timeoutMs`.
    static func authorize(port: Int, control: Int32, hello: Data, timeoutMs: Int32) -> ListenAddress? {
        guard let request = try? LineCodec.encode(ClientMessage.authorizeForward(port: port)),
              RelayBridge.writeAll(control, hello + request),
              let line = readLine(control, timeoutMs: timeoutMs),
              case .forwardAuthorized(port, let address)? = try? LineCodec.decode(ServerMessage.self, from: line)
        else { return nil }
        return address
    }

    /// One line (newline included) of at most `maxReplyBytes`, or nil on timeout, end of
    /// file, an error, or a longer line.
    static func readLine(_ fd: Int32, timeoutMs: Int32) -> Data? {
        var line = Data()
        var byte: UInt8 = 0
        var pending = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0)]
        while line.count < maxReplyBytes {
            guard poll(&pending, 1, timeoutMs) > 0, read(fd, &byte, 1) == 1 else { return nil }
            line.append(byte)
            if byte == UInt8(ascii: "\n") { return line }
        }
        return nil
    }

    /// A TCP connection to the Studio's own loopback at `port`: `[::1]` for an IPv6-only
    /// listener, else 127.0.0.1. Never any other address.
    static func connect(port: Int, address: ListenAddress) -> Int32? {
        let family = address == .loopbackV6 ? AF_INET6 : AF_INET
        // A socket that could not be made fails to connect below.
        let fd = socket(family, SOCK_STREAM, IPPROTO_TCP)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let networkPort = in_port_t(UInt16(port)).bigEndian
        let connected: Int32
        if family == AF_INET {
            var target = sockaddr_in()
            target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            target.sin_family = sa_family_t(AF_INET)
            target.sin_port = networkPort
            target.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
            connected = withUnsafePointer(to: &target) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        } else {
            var target = sockaddr_in6()
            target.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            target.sin6_family = sa_family_t(AF_INET6)
            target.sin6_port = networkPort
            target.sin6_addr = in6addr_loopback
            connected = withUnsafePointer(to: &target) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            }
        }
        guard connected == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    /// How a forward ended.
    public enum Ending: Equatable, Sendable {
        /// The Studio port closed the connection, or the laptop's side ended and the port
        /// then closed.
        case closed
        /// No traffic either way for the idle timeout.
        case idle
        /// The host ended (or broke) the control connection.
        case hostGone
        /// A read, write or poll error.
        case failed
    }

    /// Pumps `input` → `socket` and `socket` → `output` through one bounded buffer, with
    /// blocking writes (a slow side slows the other, nothing queues up). The end of `input`
    /// half-closes the port's side and the answer still flows back; the port closing ends
    /// the forward, as do `idleTimeoutMs` without traffic and any activity or hang-up on
    /// `control`.
    public static func pump(
        input: Int32,
        output: Int32,
        socket: Int32,
        control: Int32,
        idleTimeoutMs: Int32,
        wait: (UnsafeMutablePointer<pollfd>, nfds_t, Int32) -> Int32 = { poll($0, $1, $2) }
    ) -> Ending {
        let events = Int16(POLLIN)
        var fds = [
            pollfd(fd: input, events: events, revents: 0),
            pollfd(fd: socket, events: events, revents: 0),
            pollfd(fd: control, events: events, revents: 0),
        ]
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: RelayBridge.bufferSize, alignment: 1)
        defer { buffer.deallocate() }
        var ending: Ending?
        while ending == nil {
            ending = step(&fds, input: input, output: output, socket: socket, buffer: buffer, idleTimeoutMs: idleTimeoutMs, wait: wait)
        }
        return ending!
    }

    /// One wait and what it found ready; nil to keep going.
    private static func step(
        _ fds: inout [pollfd], input: Int32, output: Int32, socket: Int32, buffer: UnsafeMutableRawBufferPointer,
        idleTimeoutMs: Int32, wait: (UnsafeMutablePointer<pollfd>, nfds_t, Int32) -> Int32
    ) -> Ending? {
        let ready = wait(&fds, nfds_t(fds.count), idleTimeoutMs)
        guard ready != 0 else { return .idle }
        guard ready > 0 else { return .failed }
        if fds[2].revents != 0 { return .hostGone }
        if fds[0].revents != 0 {
            let count = read(input, buffer.baseAddress, buffer.count)
            guard count >= 0 else { return .failed }
            if count == 0 {
                // The laptop is done sending: tell the port, keep carrying its answer.
                shutdown(socket, SHUT_WR)
                fds[0].fd = -1
            } else if !RelayBridge.writeAll(socket, UnsafeRawBufferPointer(rebasing: buffer[..<count])) {
                return .failed
            }
        }
        if fds[1].revents != 0 {
            let count = read(socket, buffer.baseAddress, buffer.count)
            guard count > 0 else { return count == 0 ? .closed : .failed }
            guard RelayBridge.writeAll(output, UnsafeRawBufferPointer(rebasing: buffer[..<count])) else { return .failed }
        }
        return nil
    }
}
