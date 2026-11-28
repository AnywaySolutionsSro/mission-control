import Darwin
import Foundation

struct TestSocketError: Error {
    let call: String
    let code: Int32
}

/// A minimal POSIX Unix-socket listener in a private temp directory, for driving
/// `LocalSocketChannel` without depending on MCSocket.
final class TestSocketServer {
    let path: String
    private let directory: URL
    private let fd: Int32

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        path = directory.appendingPathComponent("s.sock").path
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw TestSocketError(call: "socket", code: errno) }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else { throw TestSocketError(call: "bind", code: errno) }
        guard listen(fd, 4) == 0 else { throw TestSocketError(call: "listen", code: errno) }
    }

    deinit {
        close(fd)
        try? FileManager.default.removeItem(at: directory)
    }

    /// Accepts one pending connection (connect completes before accept, so this does not block long).
    func accept() throws -> Int32 {
        let peer = Darwin.accept(fd, nil, nil)
        guard peer >= 0 else { throw TestSocketError(call: "accept", code: errno) }
        var on: Int32 = 1
        setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return peer
    }
}

enum RawIO {
    static func send(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                guard n > 0 else { return }
                offset += n
            }
        }
    }

    static func send(_ fd: Int32, _ text: String) {
        send(fd, Data(text.utf8))
    }

    /// Reads one line (without the newline), or nil at end of file.
    static func readLine(_ fd: Int32) -> String? {
        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        while Darwin.read(fd, &byte, 1) == 1 {
            if byte == UInt8(ascii: "\n") { return String(decoding: bytes, as: UTF8.self) }
            bytes.append(byte)
        }
        return nil
    }

    static func pipe() -> (read: Int32, write: Int32) {
        var fds: [Int32] = [-1, -1]
        _ = Darwin.pipe(&fds)
        return (fds[0], fds[1])
    }
}

extension AsyncThrowingStream where Element == Data {
    /// Collects every line as a String until the stream ends or throws.
    func strings() async throws -> [String] {
        var result: [String] = []
        for try await line in self {
            result.append(String(decoding: line, as: UTF8.self))
        }
        return result
    }
}
