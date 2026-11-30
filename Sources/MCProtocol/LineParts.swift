import Foundation

/// Long lines cut into pieces (`ServerMessage.linePart`), so that no single line is longer
/// than about 32 KiB on the wire. A line that has started cannot be overtaken, so a 512 KiB
/// diff or a logo held an approval card back for seconds on a slow link; in pieces, the card
/// goes between two of them (spec §8a.1, the L1 re-review).
///
/// The host cuts only for a client that announced `ClientFeature.lineParts`, and never the
/// event stream (a snapshot's features are read from its own line). The client joins the
/// pieces before it decodes the line (`LineAssembler`).
public enum LineParts {
    /// Lines longer than this, newline included, are cut.
    public static let splitAbove = 32 * 1_024
    /// The piece size before the link has been measured: small enough that a slow link's
    /// first approvals do not wait long behind a piece.
    public static let unmeasuredPieceBytes = 8 * 1_024
    /// The line's text per piece. JSON escapes a quote or a backslash in two bytes, so a
    /// piece's own line stays within `splitAbove` even when every byte is escaped.
    public static let textBytes = LineParts.textBytes(for: splitAbove)

    /// The text per piece for pieces whose lines stay within `limit` bytes, at least 128.
    public static func textBytes(for limit: Int) -> Int {
        max(limit / 2 - 512, 128)
    }

    /// `line` (newline included) as `linePart` messages of at most `textBytes` of its text
    /// each, cut between UTF-8 characters; nil when it is not longer than `above` or not
    /// UTF-8.
    public static func split(
        _ line: Data, id: UUID, above: Int = splitAbove, textBytes: Int = LineParts.textBytes
    ) -> [ServerMessage]? {
        guard line.count > above else { return nil }
        let body = line.last == UInt8(ascii: "\n") ? line.dropLast() : line[...]
        guard String(validating: body, as: UTF8.self) != nil else { return nil }
        var pieces: [String] = []
        var start = body.startIndex
        while start < body.endIndex {
            var end = min(start + textBytes, body.endIndex)
            // Never between the bytes of one character: back up over continuation bytes.
            while end < body.endIndex, body[end] & 0xC0 == 0x80 { end -= 1 }
            pieces.append(String(decoding: body[start..<end], as: UTF8.self))
            start = end
        }
        return pieces.enumerated().map { index, text in
            .linePart(id: id, index: index, last: index == pieces.count - 1, text: text)
        }
    }
}

/// Joins `linePart` pieces into the lines they were cut from (client side). Pieces of one id
/// arrive in order; pieces of up to `maxOpen` ids may interleave (they come from different
/// lanes). Anything else is a broken stream: `take` throws, and the connection ends and
/// starts again from a snapshot, so a line with a piece missing is never acted on.
public struct LineAssembler: Sendable {
    public enum Failure: Error, Equatable, Sendable {
        /// A piece out of order, or of an id never started.
        case outOfOrder
        /// More lines in pieces at once than `maxOpen`.
        case tooManyOpen
        /// The joined line would be longer than `LineCodec.maxLineBytes`.
        case tooLarge
    }

    /// Lines in pieces at once: one per lane is the most the host sends.
    public static let maxOpen = 8

    private var open: [UUID: (next: Int, bytes: Data)] = [:]

    public init() {}

    /// Lines still waiting for pieces.
    public var openCount: Int { open.count }

    /// The whole line once `piece` was its last piece, else nil.
    public mutating func take(id: UUID, index: Int, last: Bool, text: String) throws(Failure) -> Data? {
        var line = open.removeValue(forKey: id) ?? (next: 0, bytes: Data())
        guard index == line.next else { throw .outOfOrder }
        guard open.count < Self.maxOpen else { throw .tooManyOpen }
        line.bytes.append(contentsOf: text.utf8)
        guard line.bytes.count < LineCodec.maxLineBytes else { throw .tooLarge }
        guard !last else { return line.bytes }
        line.next += 1
        open[id] = line
        return nil
    }
}
