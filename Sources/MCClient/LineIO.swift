import Darwin
import Foundation
import MCProtocol

/// Splits a byte stream into newline-terminated lines, refusing any line (complete or
/// still pending) longer than `maxLineBytes`.
struct LineBuffer {
    let maxLineBytes: Int
    private var pending = Data()

    init(maxLineBytes: Int) {
        self.maxLineBytes = maxLineBytes
    }

    /// Appends `chunk` and returns the lines it completed, without their newlines.
    mutating func append(_ chunk: Data) throws(LineCodecError) -> [Data] {
        pending.append(chunk)
        var lines: [Data] = []
        var start = pending.startIndex
        while let newline = pending[start...].firstIndex(of: UInt8(ascii: "\n")) {
            guard newline - start <= maxLineBytes else { throw .tooLarge }
            lines.append(Data(pending[start..<newline]))
            start = newline + 1
        }
        pending = Data(pending[start...])
        guard pending.count <= maxLineBytes else { throw .tooLarge }
        return lines
    }
}

enum LinePump {
    static let chunkSize = 65_536

    /// Calls `read` until end of file or failure, passing each complete line to `yield`.
    /// Returns nil at end of file (a trailing partial line is discarded), or the error.
    static func run(
        maxLineBytes: Int = LineCodec.maxLineBytes,
        read: (UnsafeMutableRawBufferPointer) -> Int,
        yield: (Data) -> Void
    ) -> (any Error)? {
        var buffer = LineBuffer(maxLineBytes: maxLineBytes)
        return drain(read: read) { try buffer.append($0).forEach(yield) }
    }

    /// Calls `read` until end of file or failure, passing each chunk read to `chunk`.
    /// Returns nil at end of file, or the read error or the error `chunk` threw.
    static func drain(
        read: (UnsafeMutableRawBufferPointer) -> Int,
        chunk: (Data) throws -> Void
    ) -> (any Error)? {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunkSize, alignment: 1)
        defer { buffer.deallocate() }
        var count = read(buffer)
        while count > 0 {
            do {
                try chunk(Data(UnsafeRawBufferPointer(rebasing: buffer[..<count])))
            } catch {
                return error
            }
            count = read(buffer)
        }
        guard count < 0 else { return nil }
        return ChannelError.system(errno)
    }
}

/// Repeats `call` while it fails with `EINTR`.
func retryingOnInterrupt(_ call: () -> Int) -> Int {
    var result: Int
    repeat {
        result = call()
    } while result < 0 && errno == EINTR
    return result
}

/// Returns `result`, or throws `ChannelError.system(errno)` if it is negative.
@discardableResult
func check(_ result: Int32) throws -> Int32 {
    guard result >= 0 else { throw ChannelError.system(errno) }
    return result
}

/// Writes all of `data` through `write`, which returns the bytes written or -1 with `errno`.
func writeAll(_ data: Data, using write: (UnsafeRawBufferPointer) -> Int) throws {
    try data.withUnsafeBytes { raw in
        var offset = 0
        while offset < raw.count {
            let written = write(UnsafeRawBufferPointer(rebasing: raw[offset...]))
            guard written > 0 else { throw ChannelError.system(errno) }
            offset += written
        }
    }
}
