import Foundation

/// A bidirectional, newline-framed byte link to the host.
public protocol ByteChannel: Sendable {
    /// Incoming lines without their trailing newline, each at most `LineCodec.maxLineBytes`.
    /// The stream finishes at end of file or after `close()`, and throws on I/O errors or
    /// oversized lines. It may be requested only once.
    func lines() -> AsyncThrowingStream<Data, any Error>
    /// Writes `data` in full.
    func write(_ data: Data) async throws
    /// Ends the link. Idempotent; finishes `lines()`.
    func close() async
}

public enum ChannelError: Error, Equatable, Sendable {
    /// The channel was closed.
    case closed
    /// `lines()` was requested a second time.
    case alreadyReading
    /// The Unix socket path is empty, contains NUL or does not fit `sun_path`.
    case invalidSocketPath
    /// A system call failed with this `errno`.
    case system(Int32)
}
