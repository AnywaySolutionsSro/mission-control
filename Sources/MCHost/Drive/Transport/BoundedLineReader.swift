import Foundation

/// Cuts an agent's stdout into lines while holding at most one line's limit in memory.
///
/// The bytes are untrusted and are never decoded here. A line longer than `maxLineBytes` is
/// dropped up to its newline and reported once, with its length; the stream goes on with the
/// next line. A line that never ends therefore costs a counter, not memory.
struct BoundedLineReader {
    private static let newline: UInt8 = 0x0A

    private let maxLineBytes: Int
    /// The line being read, while it still fits.
    private var partial = Data()
    /// The length so far of a line that no longer fits; 0 while the current line fits.
    private var dropped = 0

    init(maxLineBytes: Int) {
        self.maxLineBytes = maxLineBytes
    }

    /// Bytes held for the unfinished line (for tests).
    var bufferedBytes: Int { partial.count }

    /// Takes the next bytes read and emits every line they complete.
    mutating func feed(_ bytes: UnsafeRawBufferPointer, _ emit: (TransportEvent) -> Void) {
        var rest = bytes[0...]
        while let end = rest.firstIndex(of: Self.newline) {
            take(rest[..<end])
            endLine(emit)
            rest = rest[(end + 1)...]
        }
        take(rest)
    }

    /// The output ended: what was read after the last newline is the last line.
    mutating func finish(_ emit: (TransportEvent) -> Void) {
        guard dropped > 0 || !partial.isEmpty else { return }
        endLine(emit)
    }

    private mutating func take(_ piece: Slice<UnsafeRawBufferPointer>) {
        if dropped == 0, partial.count + piece.count <= maxLineBytes {
            partial.append(contentsOf: piece)
        } else {
            dropped += partial.count + piece.count
            partial = Data()
        }
    }

    private mutating func endLine(_ emit: (TransportEvent) -> Void) {
        if dropped > 0 {
            emit(.oversizedLine(bytes: dropped))
        } else {
            emit(.line(partial))
        }
        dropped = 0
        partial = Data()
    }
}
