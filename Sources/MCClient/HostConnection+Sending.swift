import Foundation
import MCProtocol

/// Sending: a bounded queue and one writer task per channel.
extension HostConnection {
    /// Queues `message` for the current connection and returns at once. Throws
    /// `.notConnected` unless the state is `.connected`, and `.backpressure` when the link
    /// has not taken what is already queued. Success means queued, not written or processed
    /// by the host; a write that fails ends the link.
    public func send(_ message: ClientMessage) async throws {
        guard liveChannel != nil else { throw ConnectionError.notConnected }
        try enqueue(message)
    }

    /// Queues `message` whether or not the host has spoken (hello, pings).
    func enqueue(_ message: ClientMessage) throws {
        let line = try LineCodec.encode(message)
        if case .ping = message {
            outbound.setPing(line)
        } else {
            guard outbound.enqueue(line, bulk: message.isBulkUpload) else { throw ConnectionError.backpressure }
        }
        writerIdle?.resume()
        writerIdle = nil
    }

    func startWriter(on channel: any ByteChannel) {
        let current = generation
        writerTask = Task { await self.runWriter(on: channel, generation: current) }
    }

    func stopWriter() {
        writerTask?.cancel()
        writerTask = nil
        writerIdle?.resume()
        writerIdle = nil
    }

    /// Writes what is queued, in `SendQueue` order, until the connection ends. Only this
    /// task waits for the channel.
    private func runWriter(on channel: any ByteChannel, generation current: Int) async {
        while !Task.isCancelled {
            guard let line = outbound.next() else {
                await withCheckedContinuation { writerIdle = $0 }
                continue
            }
            do {
                try await channel.write(line)
            } catch {
                await writeFailed(on: channel, generation: current)
                return
            }
        }
    }

    /// A live link whose write failed is dead: the next attempt starts at once on a fresh
    /// transport. A channel that never took hello just ends, and the backoff applies.
    private func writeFailed(on channel: any ByteChannel, generation current: Int) async {
        guard generation == current, currentChannel != nil else { return }
        if liveChannel != nil {
            await closeDeadChannel()
        } else {
            await channel.close()
        }
    }
}
