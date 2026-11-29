import Foundation

/// The end of what a session's agent wrote lately: streamed text and command output, as it
/// came. Read for sign-in links (`HostEngine.signInLinks`); never shown, logged or stored.
///
/// Bounded: at most `capacity` bytes are kept, and appending costs amortized time linear in
/// the text appended, however small the pieces.
struct RecentOutput: Sendable {
    /// Bytes kept. The buffer is cut back to this once it holds twice as much.
    static let capacity = 64 << 10

    private var buffer = ""
    /// Bytes copied when the buffer was cut back: never more than the bytes appended.
    private(set) var trimmedCopies = 0

    /// Adds `text` at the end. Older text beyond `capacity` is dropped.
    mutating func append(_ text: String) {
        buffer += text.utf8.count > Self.capacity ? Self.tail(of: text, maxBytes: Self.capacity) : text
        guard buffer.utf8.count > 2 * Self.capacity else { return }
        buffer = Self.tail(of: buffer, maxBytes: Self.capacity)
        trimmedCopies += buffer.utf8.count
    }

    /// The newest text, at most `maxBytes` bytes of it, starting at a whole Unicode scalar.
    func text(maxBytes: Int = 16 << 10) -> String {
        Self.tail(of: buffer, maxBytes: maxBytes)
    }

    /// The last `maxBytes` bytes of `text` (none for a limit below 1), moved forward to the
    /// first whole Unicode scalar: at most three bytes more are dropped.
    static func tail(of text: String, maxBytes: Int) -> String {
        let utf8 = text.utf8
        guard maxBytes > 0 else { return "" }
        guard utf8.count > maxBytes else { return text }
        let scalars = text.unicodeScalars
        var start = utf8.index(utf8.endIndex, offsetBy: -maxBytes)
        while start.samePosition(in: scalars) == nil {
            start = utf8.index(after: start)
        }
        return String(scalars[start...])
    }
}
