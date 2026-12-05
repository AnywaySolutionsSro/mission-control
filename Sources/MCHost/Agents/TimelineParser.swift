import MCProtocol

/// Turns an agent's transcript, one line at a time, into the session view's timeline.
/// One parser reads one transcript file from its start; it keeps what it needs to match
/// later lines to earlier ones (a tool result to its call).
public protocol TimelineParser: Sendable {
    /// One complete line (no trailing newline) of the agent's transcript. Returns new items
    /// and items that replace earlier ones (same id). Never throws: bad lines are skipped.
    mutating func consume(line: Substring) -> [TimelineItem]
}
