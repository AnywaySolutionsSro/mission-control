// Sources/MCHost/Agents/TimelineParser.swift
import MCProtocol
public protocol TimelineParser: Sendable {
    /// One complete line (no trailing newline) of the agent's transcript. Returns new items
    /// and items that replace earlier ones (same id). Never throws: bad lines are skipped.
    mutating func consume(line: Substring) -> [TimelineItem]
}
