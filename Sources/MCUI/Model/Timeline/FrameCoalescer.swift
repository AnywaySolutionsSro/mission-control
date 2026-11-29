import Foundation
import MCProtocol

/// Holds updates that arrive faster than the display draws, and hands them out at most once
/// per frame (spec §8a.2: "the client applies at most one update per frame").
///
/// - A later update with the id of one held replaces it where it stands, when `replaces`
///   allows; otherwise it is held after it. Order is otherwise the order of arrival.
/// - A frame opens with the first update held. `drain` returns nothing until the frame is
///   over: one frame after it opened, or one frame after the last hand-out when that is
///   later than its opening.
/// - `passes` is the leading edge: with nothing held and no hand-out in the last frame, the
///   caller applies its update at once, and that counts as this frame's hand-out.
///
/// Pure: time comes in as an argument.
struct FrameCoalescer<Update: Identifiable> {
    let frame: TimeInterval
    private let replaces: (Update, Update) -> Bool
    private var held: [Update] = []
    private var places: [Update.ID: Int] = [:]
    /// When `drain` first returns what is held; nil with nothing held.
    private(set) var deadline: Date?
    private var lastHandOut: Date?

    /// `replaces(old, new)` says whether `new` may take `old`'s place (they share an id).
    init(frame: Duration = FeelBudget.frame, replaces: @escaping (Update, Update) -> Bool = { _, _ in true }) {
        self.frame = frame.timeInterval
        self.replaces = replaces
    }

    var count: Int { held.count }
    var isEmpty: Bool { held.isEmpty }

    mutating func push(_ update: Update, at now: Date) {
        if held.isEmpty {
            deadline = lastHandOut.map { max(now, $0.addingTimeInterval(frame)) } ?? now.addingTimeInterval(frame)
        }
        if let place = places[update.id], replaces(held[place], update) {
            held[place] = update
        } else {
            places[update.id] = held.count
            held.append(update)
        }
    }

    /// Everything held, once the frame is over; nothing before.
    mutating func drain(at now: Date) -> [Update] {
        guard let deadline, now >= deadline else { return [] }
        return flush(at: now)
    }

    /// Everything held, now.
    mutating func flush(at now: Date) -> [Update] {
        defer {
            held = []
            places = [:]
            deadline = nil
        }
        lastHandOut = now
        return held
    }

    /// True when an update arriving now needs no holding: nothing is held and the last
    /// hand-out is at least a frame old. The caller applies it, which is this frame's hand-out.
    mutating func passes(at now: Date) -> Bool {
        guard held.isEmpty, lastHandOut.map({ now.timeIntervalSince($0) >= frame }) ?? true else { return false }
        lastHandOut = now
        return true
    }
}

/// The model's per-frame gate for timeline items, and what it knows about idle sessions.
@MainActor
final class TimelineFlow {
    typealias Scheduler = @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void

    /// Off until something draws the conversation (`AppModel.runClock`): a model nothing
    /// draws applies every batch at once.
    var isCoalescing = false
    var coalescer = FrameCoalescer<TimelineItem>(replaces: TimelineFlow.replaces)
    /// A hand-out is scheduled for the end of the open frame.
    var isScheduled = false
    /// Runs its closure after a delay in seconds.
    var schedule: Scheduler = { delay, body in _ = TimelineFlow.run(after: delay, body) }
    /// Since when each session held is neither shown nor watched.
    var idleSince: [String: Date] = [:]
    /// Batches handed to a store, and frames that ended with something held: for tests.
    private(set) var applied = 0

    func noteApplied() {
        applied += 1
    }

    /// Whether `new` may replace `old` (same id) before either reached the store. Only when
    /// the store would treat `new` the way it treated `old`: the same kind of record, and
    /// for a tool call the same place (its own id, its parent, question or not). Otherwise
    /// both are applied in order, as without coalescing.
    nonisolated static func replaces(_ old: TimelineItem, _ new: TimelineItem) -> Bool {
        switch (old.kind, new.kind) {
        case (.userMessage, .userMessage), (.userMessage, .assistantText), (.assistantText, .userMessage),
             (.assistantText, .assistantText), (.notice, .notice), (.plan, .plan), (.unknown, .unknown):
            true
        case (.toolCall(let before), .toolCall(let after)):
            before.toolUseId == after.toolUseId && before.parentToolUseId == after.parentToolUseId
                && (before.question == nil) == (after.question == nil)
        default:
            false
        }
    }

    /// Runs `body` on the main actor after `delay` seconds.
    @discardableResult
    nonisolated static func run(after delay: TimeInterval, _ body: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(max(0, delay)))
            body()
        }
    }
}
