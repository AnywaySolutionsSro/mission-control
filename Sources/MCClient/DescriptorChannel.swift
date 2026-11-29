import Darwin
import Dispatch
import Foundation
import Synchronization

/// The shared core of the file-descriptor channels: a reader thread that frames lines,
/// writes on a private serial queue, and close/release hooks.
///
/// A write blocks while the peer does not take the bytes (a full ssh pipe), so it runs on
/// its own queue and never holds a thread of the cooperative pool.
///
/// `interrupt` must make a blocked `read` on `readFD` and a blocked `write` on `writeFD`
/// return (for example `shutdown` or terminating the child process) and be safe to call
/// more than once. `release` closes the descriptors; it runs exactly once, from `deinit`,
/// which cannot happen while the reader thread or a queued write is running because both
/// retain the channel.
final class DescriptorChannel: Sendable {
    private struct State {
        var closed = false
        var reading = false
    }

    private let readFD: Int32
    private let writeFD: Int32
    private let interrupt: @Sendable () -> Void
    private let release: @Sendable () -> Void
    private let state = Mutex(State())
    private let received = Atomic<Int64>(0)
    private let writeQueue = DispatchQueue(label: "octopod.channel.write")

    init(
        readFD: Int32,
        writeFD: Int32,
        interrupt: @escaping @Sendable () -> Void,
        release: @escaping @Sendable () -> Void
    ) {
        self.readFD = readFD
        self.writeFD = writeFD
        self.interrupt = interrupt
        self.release = release
        // A write to a vanished peer then fails with EPIPE instead of killing the app.
        // This fails only for an invalid descriptor, which the first write reports anyway.
        _ = fcntl(writeFD, F_SETNOSIGPIPE, 1)
    }

    deinit {
        interrupt()
        release()
    }

    func lines() -> AsyncThrowingStream<Data, any Error> {
        let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        let alreadyReading = state.withLock { state in
            defer { state.reading = true }
            return state.reading
        }
        guard !alreadyReading else {
            continuation.finish(throwing: ChannelError.alreadyReading)
            return stream
        }
        Thread { [self] in
            let error = LinePump.run(
                read: { buffer in
                    let count = retryingOnInterrupt { read(readFD, buffer.baseAddress, buffer.count) }
                    received.add(Int64(max(count, 0)), ordering: .relaxed)
                    return count
                },
                yield: { continuation.yield($0) }
            )
            continuation.finish(throwing: error)
        }.start()
        return stream
    }

    /// Bytes read so far, counted as they arrive (not per line).
    var bytesReceived: Int64 { received.load(ordering: .relaxed) }

    /// Writes `data` in full, in the order of the calls.
    func write(_ data: Data) async throws {
        guard !state.withLock({ $0.closed }) else { throw ChannelError.closed }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            writeQueue.async { [self] in
                continuation.resume(with: Result {
                    try writeAll(data) { bytes in
                        retryingOnInterrupt { Darwin.write(writeFD, bytes.baseAddress, bytes.count) }
                    }
                })
            }
        }
    }

    func close() {
        state.withLock { $0.closed = true }
        interrupt()
    }
}
