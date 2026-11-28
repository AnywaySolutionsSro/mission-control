/// Splits a byte stream into lines. Holds at most one line (`maxLineBytes`) plus nothing
/// else: a longer line is dropped as soon as it passes the cap, and the bytes after it are
/// discarded until its newline. Lines that are empty or not valid UTF-8 are skipped.
struct TranscriptLineBuffer: Sendable {
    let maxLineBytes: Int
    private var pending: [UInt8] = []
    /// Inside a line that already passed the cap.
    private var discarding = false

    init(maxLineBytes: Int) {
        self.maxLineBytes = maxLineBytes
    }

    mutating func clear() {
        pending = []
        discarding = false
    }

    /// Feeds `bytes`, calling `emit` for every complete line in order.
    mutating func feed(_ bytes: UnsafeBufferPointer<UInt8>, _ emit: (Substring) -> Void) {
        var rest = bytes[bytes.startIndex...]
        while let newline = rest.firstIndex(of: UInt8(ascii: "\n")) {
            append(rest[..<newline])
            if !discarding, let line = String(validating: pending, as: UTF8.self), !line.isEmpty {
                emit(Substring(line))
            }
            pending.removeAll(keepingCapacity: true)
            discarding = false
            rest = rest[(newline + 1)...]
        }
        append(rest)
    }

    private mutating func append(_ bytes: Slice<UnsafeBufferPointer<UInt8>>) {
        guard !discarding else { return }
        guard pending.count + bytes.count <= maxLineBytes else {
            pending = []
            discarding = true
            return
        }
        pending.append(contentsOf: bytes)
    }
}
