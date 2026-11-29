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
/// - The clock may jump (a wall clock that is set). Nothing held ever waits more than one
///   frame from when the frame opened, and a clock that moved back ends the frame: a
///   hand-out time in the future is not believed.
///
/// Pure: time comes in as an argument.
struct FrameCoalescer<Update: Identifiable> {
    let frame: TimeInterval
    private let replaces: (Update, Update) -> Bool
    private var held: [Update] = []
    private var places: [Update.ID: Int] = [:]
    /// When the open frame opened and when `drain` first returns what is held; nil with
    /// nothing held.
    private var open: (since: Date, deadline: Date)?
    private var lastHandOut: Date?

    /// `replaces(old, new)` says whether `new` may take `old`'s place (they share an id).
    init(frame: Duration = FeelBudget.frame, replaces: @escaping (Update, Update) -> Bool = { _, _ in true }) {
        self.frame = frame.timeInterval
        self.replaces = replaces
    }

    var count: Int { held.count }
    var isEmpty: Bool { held.isEmpty }
    /// When `drain` first returns what is held: at most one frame after the frame opened.
    var deadline: Date? { open?.deadline }

    /// How long from `now` until what is held is due: never negative, never over one frame.
    func delay(at now: Date) -> TimeInterval? {
        open.map { min(frame, max(0, $0.deadline.timeIntervalSince(now))) }
    }

    mutating func push(_ update: Update, at now: Date) {
        if open == nil {
            let frameEnd = now.addingTimeInterval(frame)
            let afterLast = lastHandOut.map { max(now, $0.addingTimeInterval(frame)) } ?? frameEnd
            open = (now, min(afterLast, frameEnd))
        }
        if let place = places[update.id], replaces(held[place], update) {
            held[place] = update
        } else {
            places[update.id] = held.count
            held.append(update)
        }
    }

    /// Everything held, once the frame is over (or the clock moved back past its opening);
    /// nothing before.
    mutating func drain(at now: Date) -> [Update] {
        guard let open, now >= open.deadline || now < open.since else { return [] }
        return flush(at: now)
    }

    /// Everything held, now.
    mutating func flush(at now: Date) -> [Update] {
        defer {
            held = []
            places = [:]
            open = nil
        }
        lastHandOut = now
        return held
    }

    /// True when an update arriving now needs no holding: nothing is held and the last
    /// hand-out is at least a frame old, or lies in the future (the clock moved back). The
    /// caller applies it, which is this frame's hand-out.
    mutating func passes(at now: Date) -> Bool {
        let elapsed = lastHandOut.map(now.timeIntervalSince) ?? frame
        guard held.isEmpty, elapsed >= frame || elapsed < 0 else { return false }
        lastHandOut = now
        return true
    }
}

/// The model's per-frame gate for timeline items, and what it knows about idle sessions.
@MainActor
final class TimelineFlow {
    typealias Scheduler = @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void

    /// Off until a window draws the conversation (`AppModel.coalesceTimelineFrames`, called
    /// by `RootView`): a model nothing draws applies every batch at once.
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
