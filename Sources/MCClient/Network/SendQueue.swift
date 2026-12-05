import Foundation
import MCProtocol

/// What `HostConnection` has yet to write to its channel, so a send never waits for the
/// link: a full ssh pipe holds up the writer task, never the connection.
///
/// Order: the newest ping, then everything else in the order sent, then attachment
/// uploads. A ping overtakes the rest because it is the heartbeat and carries the
/// acknowledgement (`LinkAck`); only the newest is kept. Uploads go last, so a decision or
/// an interrupt sent during an upload waits for one chunk at most, never for the file.
/// Other messages are never reordered: an interrupt must not overtake the text before it.
///
/// Bounded: past `limitBytes` queued, a send is refused (`ConnectionError.backpressure`).
struct SendQueue: Sendable {
    let limitBytes: Int
    private var ping: Data?
    private var normal: [Data] = []
    private var bulk: [Data] = []
    /// Bytes queued, the ping aside.
    private(set) var bytes = 0

    init(limitBytes: Int = HostConnection.defaultSendLimitBytes) {
        self.limitBytes = limitBytes
    }

    var isEmpty: Bool { ping == nil && normal.isEmpty && bulk.isEmpty }

    /// Replaces the queued ping, if any.
    mutating func setPing(_ line: Data) {
        ping = line
    }

    /// Queues a line; false when it does not fit. An empty queue takes any line.
    mutating func enqueue(_ line: Data, bulk isBulk: Bool) -> Bool {
        guard bytes == 0 || bytes + line.count <= limitBytes else { return false }
        bytes += line.count
        if isBulk {
            bulk.append(line)
        } else {
            normal.append(line)
        }
        return true
    }

    /// The line to write next, or nil when nothing is queued.
    mutating func next() -> Data? {
        if let line = ping {
            ping = nil
            return line
        }
        guard !isEmpty else { return nil }
        let line = normal.isEmpty ? bulk.removeFirst() : normal.removeFirst()
        bytes -= line.count
        return line
    }
}

extension ClientMessage {
    /// An attachment upload's messages: they keep their order among themselves and yield to
    /// everything else (`SendQueue`).
    var isBulkUpload: Bool {
        switch self {
        case .beginAttachment, .attachmentChunk, .endAttachment, .cancelAttachment: true
        default: false
        }
    }
}
