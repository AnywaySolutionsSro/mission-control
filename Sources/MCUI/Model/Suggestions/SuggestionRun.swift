import Foundation
import MCProtocol

/// Where an update started from a row stands, and the last of its log, as the row shows it.
public struct SuggestionRun: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// Sent, not answered yet.
        case starting
        case running
        case succeeded
        case failed(status: Int32)
        /// Nothing ran, for this (cleaned) reason.
        case refused(String)
        /// The link dropped while it ran: the Studio may still be running it.
        case lost
    }

    public let phase: Phase
    /// The last lines of the log, cleaned (`SuggestionLog.lines`).
    public let log: [String]
    /// When a `starting` run was sent (`SuggestionsStore.expireStarts`).
    let startedAt: Date?

    public init(phase: Phase, log: [String] = []) {
        self.init(phase: phase, log: log, startedAt: nil)
    }

    init(phase: Phase, log: [String] = [], startedAt: Date?) {
        self.phase = phase
        self.log = log
        self.startedAt = startedAt
    }

    init(_ state: UpdateState, logTail: String) {
        switch state {
        case .running: phase = .running
        case .succeeded: phase = .succeeded
        case .failed(let status): phase = .failed(status: status)
        case .refused(let reason): phase = .refused(CardText.plain(reason, maxLength: SuggestionLog.reasonLength))
        }
        log = SuggestionLog.lines(logTail)
        startedAt = nil
    }

    public var isActive: Bool { phase == .starting || phase == .running }

    /// The result chip's text once the run ended; nil while it runs.
    public var result: String? {
        switch phase {
        case .starting, .running: nil
        case .succeeded: "Updated"
        case .failed(let status) where status == SuggestionLog.timedOutStatus: "Stopped after 15 minutes"
        case .failed(let status): "Failed · exit status \(status)"
        case .refused(let reason): "Not run: " + reason
        case .lost: "Link lost: it may still be running on the Studio"
        }
    }
}

/// The log as a row shows it: its last lines only, each cleaned, so a fast update streams
/// without the row growing or the main actor reading 64 KiB on every tick.
enum SuggestionLog {
    /// Lines kept, and the bytes read from the end of the tail before splitting.
    static let maxLines = 200
    static let maxBytes = 32 << 10
    static let lineLength = 400
    static let reasonLength = 160
    /// The host's status for an update stopped after its time limit.
    static let timedOutStatus: Int32 = 124

    static func lines(_ tail: String) -> [String] {
        let utf8 = tail.utf8
        let cut = utf8.count > maxBytes
        let text = cut ? String(decoding: utf8.suffix(maxBytes), as: UTF8.self) : tail
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        // A cut tail starts in the middle of a line, and a log ends with a line break.
        if cut, !lines.isEmpty { lines.removeFirst() }
        if lines.last?.isEmpty == true { lines.removeLast() }
        return lines.suffix(maxLines).map { CardText.plain(String($0), maxLength: lineLength) }
    }
}
