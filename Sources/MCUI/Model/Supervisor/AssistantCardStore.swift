import Foundation
import MCProtocol
import Observation

/// One long payload of a card: the record's (row 0), or a batch row's.
public struct PayloadKey: Hashable, Sendable {
    public let id: UUID
    public let row: Int
}

/// What this client knows of the assistant's proposal records and their cards (spec §4.3,
/// §8.4, §8.5): each record by its message, which card the keyboard is on, which long
/// payloads the user opened, a batch's ticked rows, and what was sent and not yet answered.
///
/// A card never takes the keyboard by itself: `focused` changes only by the user's keys or
/// clicks (`AppModel+AssistantCards`), never when a record arrives.
@MainActor
@Observable
public final class AssistantCardStore {
    /// Records kept; the oldest go first.
    static let maxRecords = 512
    /// Global notes kept (the host keeps at most twenty).
    static let maxGlobalNotes = 64

    /// The record of each message that has one, by message id.
    public private(set) var records: [UUID: SupervisorProposal] = [:]
    /// Message ids in the order their records arrived, for `maxRecords`.
    @ObservationIgnored private var arrival: [UUID] = []
    /// The card the keyboard is on (a record's id), and where it is drawn.
    public internal(set) var focused: UUID?
    public internal(set) var focusedSurface: CardSurface?
    /// Where the keyboard was when it moved to the card: Escape goes back there.
    public enum FocusOrigin: Equatable, Sendable { case composer, board }
    public internal(set) var focusOrigin: FocusOrigin = .composer
    /// Payloads the user opened ("Show all"): a record's, or one row's of a batch.
    public internal(set) var opened: Set<PayloadKey> = []
    /// Each batch's rows the user unticked; every row not started is ticked by default.
    public internal(set) var unticked: [UUID: Set<Int>] = [:]
    /// Records this client acted on or dismissed, with no answer yet: they do not send again.
    public internal(set) var sending: Set<UUID> = []
    /// The brief rows this client asked to start, per record: their drafts start at once.
    @ObservationIgnored var briefStarts: [UUID: Set<Int>] = [:]
    /// A batch's one proof, per record, until its last row started.
    @ObservationIgnored var batchProofs: [UUID: BatchProof] = [:]
    /// The revised brief this client sent (`reviseBrief`), per record, until its draft arrives.
    @ObservationIgnored var revisions: [UUID: SessionBrief] = [:]
    /// The start sheet, while the user edits a brief.
    public internal(set) var briefSheet: BriefSheetDraft?
    /// Brief card models by message and row: the cleaned prompt is made once per brief.
    @ObservationIgnored private var briefModels: [PayloadKey: BriefCardModel] = [:]
    /// Their keys, least recently used first.
    @ObservationIgnored private var briefUse = LRUOrder<PayloadKey>()
    /// Brief card models kept: every row of every kept record.
    static let maxBriefModels = maxRecords * BoardLimits.batch

    /// The card model of `brief`, row `row` of message `messageId`: the one made before when
    /// it is of this same brief, else a new one, kept; the least recently used goes first.
    func briefModel(messageId: UUID, row: Int, _ brief: SessionBrief) -> BriefCardModel {
        let key = PayloadKey(id: messageId, row: row)
        briefUse.touch(key)
        if let known = briefModels[key], known.brief == brief { return known }
        if briefUse.count > Self.maxBriefModels, let oldest = briefUse.removeOldest() { briefModels[oldest] = nil }
        let made = BriefCardModel(brief)
        briefModels[key] = made
        return made
    }

    /// Brief card models kept now.
    var briefModelCount: Int { briefModels.count }

    /// The records, newest first.
    var newestFirst: [SupervisorProposal] {
        arrival.reversed().compactMap { records[$0] }
    }

    /// The global notes, as the host last sent them (`globalNotes`).
    public private(set) var globalNotes: [SupervisorNote] = []

    public init() {}

    // MARK: The host's messages

    /// Keeps `proposal` for its message. A message's record never changes its id: another
    /// record for the same message is ignored. A record that is no longer open is no longer sent.
    func apply(_ proposal: SupervisorProposal) {
        if let known = records[proposal.messageId], known.id != proposal.id { return }
        if records[proposal.messageId] == nil {
            arrival.append(proposal.messageId)
            if arrival.count > Self.maxRecords {
                let dropped = arrival.removeFirst()
                if let gone = records.removeValue(forKey: dropped) { forget(gone.id, message: dropped) }
            }
        }
        records[proposal.messageId] = proposal
        if proposal.state != .open {
            refused(proposal.id)
            if briefSheet?.proposalId == proposal.id { briefSheet = nil }
        }
    }

    func apply(globalNotes notes: [SupervisorNote]) {
        globalNotes = Array(notes.prefix(Self.maxGlobalNotes))
    }

    /// The record with this id.
    func record(id: UUID) -> SupervisorProposal? {
        records.values.first { $0.id == id }
    }

    /// The host refused what this client sent for `id`: its card may be used again.
    func refused(_ id: UUID) {
        sending.remove(id)
        briefStarts[id] = nil
        batchProofs[id] = nil
        revisions[id] = nil
    }

    /// The link went down: nothing sent is waiting any more, and no card holds the keyboard.
    func linkLost() {
        sending = []
        briefStarts = [:]
        batchProofs = [:]
        revisions = [:]
        briefSheet = nil
        focused = nil
        focusedSurface = nil
    }

    private func forget(_ id: UUID, message: UUID) {
        opened = opened.filter { $0.id != id }
        for row in 0..<BoardLimits.batch {
            let key = PayloadKey(id: message, row: row)
            briefUse.remove(key)
            briefModels[key] = nil
        }
        unticked[id] = nil
        refused(id)
        if focused == id {
            focused = nil
            focusedSurface = nil
        }
    }

    // MARK: A batch's rows

    /// The ticked rows of a batch of `count` briefs, leaving out those `started`.
    func ticked(_ id: UUID, count: Int, started: Set<Int> = []) -> [Int] {
        (0..<min(count, BoardLimits.batch)).filter { !(unticked[id]?.contains($0) ?? false) && !started.contains($0) }
    }

    func toggle(_ row: Int, of id: UUID) {
        var rows = unticked[id] ?? []
        if rows.remove(row) == nil { rows.insert(row) }
        unticked[id] = rows
    }
}
