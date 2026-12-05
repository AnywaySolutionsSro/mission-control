import Foundation
import MCProtocol

/// The reply being written in one thread while the user waits (assistant spec §8.6): the
/// text so far, cleaned and bounded as a stored reply is, and how much of it each client
/// was sent. Its deltas append by Unicode scalars, like a session's (`timelineAppend`).
///
/// - Text is cleaned as it comes (`SupervisorText.clean`, one chunk at a time; a CR at the
///   end of one chunk and an LF at the start of the next make one newline), and kept to
///   `ThreadStreamWire.maxDraftBytes`. The whole reply replaces it at the end.
/// - A client is sent what it lacks: the first delta at once, later ones at most every
///   `DeltaPacer` interval for its backlog, unless `force` (before an activity line). What
///   the pace holds back is due at `due(for:backlog:)`; the service flushes it then.
/// - `restart` empties the draft: every client's next delta starts again at offset 0.
struct ThreadDraft: Sendable {
    let thread: String
    let messageId: UUID
    /// The run writing it: only that run's steps and end touch it.
    let run: UUID
    /// How early a pace counts as run out: a date's rounding must not hold text back again.
    static let slack: TimeInterval = 0.001
    private(set) var text = ""
    private(set) var scalars = 0
    private var endsWithCR = false
    private var sent: [UUID: (scalars: Int, at: Date)] = [:]

    init(thread: String, messageId: UUID, run: UUID) {
        self.thread = thread
        self.messageId = messageId
        self.run = run
    }

    mutating func restart() {
        text = ""
        scalars = 0
        endsWithCR = false
        sent = [:]
    }

    /// Adds model text, cleaned; what would pass the bound is dropped.
    mutating func append(_ raw: String) {
        var chunk = Substring(raw).unicodeScalars
        if endsWithCR, chunk.first == "\n" { chunk = chunk.dropFirst() }
        guard let last = chunk.last else { return }
        endsWithCR = last == "\r"
        let cleaned = SupervisorText.clean(String(String.UnicodeScalarView(chunk)), maxBytes: .max)
        var room = ThreadStreamWire.maxDraftBytes - text.utf8.count
        var kept = String.UnicodeScalarView()
        for scalar in cleaned.unicodeScalars {
            room -= String(scalar).utf8.count
            guard room >= 0 else { break }
            kept.append(scalar)
        }
        text.unicodeScalars.append(contentsOf: kept)
        scalars += kept.count
    }

    /// Forgets what `client` was sent: its next delta starts at offset 0.
    mutating func forget(_ client: UUID) {
        sent[client] = nil
    }

    /// When `client` may next be sent the text its pace held back; nil when it is owed
    /// nothing, or was never sent anything (its first delta goes as soon as it has room).
    func due(for client: UUID, backlog: Int) -> Date? {
        guard let last = sent[client], scalars > last.scalars else { return nil }
        var pacer = DeltaPacer()
        return last.at.addingTimeInterval(pacer.interval(backlog: backlog))
    }

    /// The delta `client` is due now, if any: the text after what it was sent.
    mutating func delta(for client: UUID, backlog: Int, now: Date, force: Bool) -> ServerMessage? {
        let last = sent[client]
        let from = last?.scalars ?? 0
        guard scalars > from else { return nil }
        if !force, let last {
            var pacer = DeltaPacer()
            guard now.timeIntervalSince(last.at) + Self.slack >= pacer.interval(backlog: backlog) else { return nil }
        }
        sent[client] = (scalars, now)
        let more = String(String.UnicodeScalarView(text.unicodeScalars.dropFirst(from)))
        return .threadDelta(thread: thread, messageId: messageId, offset: from, text: more)
    }
}
