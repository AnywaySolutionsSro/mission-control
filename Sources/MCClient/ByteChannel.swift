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
    /// Bytes read from the link so far, whole lines or not. It grows while a long line is
    /// still arriving, which is how a slow link is told from a dead one. A channel that
    /// cannot count reports 0.
    var bytesReceived: Int64 { get }
    /// After `close()`: a short, sanitized explanation of why the link ended (for example
    /// the tail of ssh's stderr), or nil if there is none.
    func diagnostics() async -> String?
}

extension ByteChannel {
    public var bytesReceived: Int64 { 0 }
    public func diagnostics() async -> String? { nil }
}

public enum ChannelError: Error, Equatable, Sendable {
    /// The channel was closed.
    case closed
    /// `lines()` was requested a second time.
    case alreadyReading
    /// The Unix socket path is empty, contains NUL or does not fit `sun_path`.
    case invalidSocketPath
    /// The process listening on the Unix socket is not the expected user.
    case peerRejected
    /// A system call failed with this `errno`.
    case system(Int32)
}
