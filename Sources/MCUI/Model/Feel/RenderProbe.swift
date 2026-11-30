import MCProtocol
import SwiftUI

/// Counts what the window does: the `body` evaluations of the views the feel budgets watch
/// (FEEL2), the root's layout passes and minimum-size questions, frames, scroll events,
/// writes of observed state by source, and the messages to and from the host (FEEL3).
///
/// Tests put one in the environment (`\.renderProbe`) and on the model (`AppModel.probe`).
/// The app makes one only while performance diagnostics are on (`PerfDiagnostics`); without
/// one, every counting site is a nil check. Everything is counted on the main actor, so the
/// counters are plain integers: no locks, and nothing is allocated per frame once a key has
/// been seen.
@MainActor
final class RenderProbe {
    /// The views whose `body` evaluations are counted.
    enum Site: String, Hashable, Sendable, CaseIterable {
        case sidebar, sessionsBoard, sessionView, sessionHeader, conversationBody, conversationList, timelineRow
        case gitChip, projectBadge, composer, hoverReader
    }

    /// Writes of observed state, by what wrote them.
    enum Write: String, Hashable, Sendable, CaseIterable {
        case conversationScrolled, latency, clock, timelineApply, hover
    }

    private(set) var counts: [Site: Int] = [:]
    private(set) var writes: [Write: Int] = [:]
    /// How often the conversation was sized (`SizingProbe`), and with which proposals.
    private(set) var sizings: [ProposedViewSize] = []
    private(set) var scrollEvents = 0
    private(set) var timelineUpdates = 0
    private(set) var rootLayouts = 0
    private(set) var rootLayoutTime: Duration = .zero
    private(set) var minimumSizings = 0
    private(set) var minimumSizingTime: Duration = .zero
    let frames = FrameTally()
    let messages = MessageTally()
    /// The window and its display, as the frame meter last saw them (kept across resets).
    var display: DisplayInfo?

    func note(_ site: Site) {
        counts[site, default: 0] += 1
    }

    func count(_ site: Site) -> Int {
        counts[site] ?? 0
    }

    func noteWrite(_ source: Write) {
        writes[source, default: 0] += 1
    }

    func noteSizing(_ proposal: ProposedViewSize) {
        sizings.append(proposal)
    }

    func noteScroll() {
        scrollEvents += 1
    }

    func noteTimelineUpdate() {
        timelineUpdates += 1
    }

    /// The window's root was sized (`WindowMinimum`): for its minimum, or for a layout.
    func noteRootSizing(isMinimum: Bool, took elapsed: Duration) {
        if isMinimum {
            minimumSizings += 1
            minimumSizingTime += elapsed
        } else {
            rootLayoutTime += elapsed
        }
    }

    /// The window's root placed its content: one layout pass.
    func noteRootLayout(took elapsed: Duration) {
        rootLayouts += 1
        rootLayoutTime += elapsed
    }

    /// Back to nothing counted: a test's next step, or the diagnostics' next second.
    func reset() {
        counts = [:]
        writes = [:]
        sizings = []
        scrollEvents = 0
        timelineUpdates = 0
        rootLayouts = 0
        rootLayoutTime = .zero
        minimumSizings = 0
        minimumSizingTime = .zero
        frames.reset()
        messages.reset()
    }
}

/// The display's frames: how many came, how many came late for the display's own rate,
/// and the longest gap between two.
@MainActor
final class FrameTally {
    private(set) var count = 0
    private(set) var overBudget = 0
    private(set) var longest: TimeInterval = 0
    /// The display's frame budget (1 / its refresh rate), from the last frame.
    private(set) var budget: TimeInterval = 0
    private var last: TimeInterval?

    /// A frame at `timestamp` (seconds) on a display with `budget` per frame. A gap of more
    /// than one and a half budgets is a frame over budget: at least one was missed.
    func note(timestamp: TimeInterval, budget: TimeInterval) {
        self.budget = budget
        defer { last = timestamp }
        guard let last, timestamp > last else { return }
        let gap = timestamp - last
        count += 1
        longest = max(longest, gap)
        if gap > budget * 1.5 {
            overBudget += 1
        }
    }

    /// A new second starts; the next frame's gap is still measured from the last one.
    func reset() {
        count = 0
        overBudget = 0
        longest = 0
    }
}

/// The messages to and from the host, by kind, and the time from a request to its answer
/// being applied.
@MainActor
final class MessageTally {
    /// Which request each answer answers, by their wire names.
    static let answers: [String: String] = [
        "timeline": "watchTimeline", "artifacts": "listArtifacts", "gitInfo": "gitStatus",
    ]
    /// How many requests of one kind wait for their answer at most (older ones are dropped).
    static let pendingCap = 16

    private(set) var sent: [String: Int] = [:]
    private(set) var received: [String: Int] = [:]
    /// Items carried by the timeline and artifact answers applied.
    private(set) var items = 0
    /// The longest time from a request to its answer applied, by request.
    private(set) var answerTimes: [String: Duration] = [:]
    private var pending: [String: [ContinuousClock.Instant]] = [:]

    func noteSent(_ kind: String, at now: ContinuousClock.Instant) {
        sent[kind, default: 0] += 1
        guard Self.answers.values.contains(kind) else { return }
        var waiting = pending[kind, default: []]
        waiting.append(now)
        pending[kind] = Array(waiting.suffix(Self.pendingCap))
    }

    /// `kind` arrived and was applied at `now`, carrying `items` items.
    func noteApplied(_ kind: String, items: Int, at now: ContinuousClock.Instant) {
        received[kind, default: 0] += 1
        self.items += items
        guard let request = Self.answers[kind], let sentAt = pending[request]?.first else { return }
        pending[request]?.removeFirst()
        answerTimes[request] = max(answerTimes[request] ?? .zero, now - sentAt)
    }

    /// A new second: the counts start again; requests still waiting keep waiting.
    func reset() {
        sent = [:]
        received = [:]
        items = 0
        answerTimes = [:]
    }

    /// A message's kind: its case name, as on the wire.
    nonisolated static func kind(of message: ServerMessage) -> String {
        caseName(message)
    }

    /// An enum value's case name: the label of its payload, or the value itself without one.
    nonisolated static func caseName(_ value: Any) -> String {
        Mirror(reflecting: value).children.first?.label ?? String(describing: value)
    }

    /// The items an answer carries: a timeline's or an artifact listing's.
    nonisolated static func items(in message: ServerMessage) -> Int {
        switch message {
        case .timeline(_, let items, _): items.count
        case .artifacts(_, let items): items.count
        default: 0
        }
    }
}

extension EnvironmentValues {
    @Entry var renderProbe: RenderProbe?
}

/// Passes its one subview through unchanged, telling `probe` each time it is sized: where
/// a test counts how often a part of the window is measured. Without a probe it only
/// passes through.
struct SizingProbe: Layout {
    let probe: RenderProbe?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        if let probe {
            MainActor.assumeIsolated { probe.noteSizing(proposal) }
        }
        return subviews.first?.sizeThatFits(proposal) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// Reads the model inside its own `body`: what `content` reads invalidates this view only,
/// never the view that built it. For a value that changes on its own clock (the time, the
/// link's round trip) inside a view that should not be drawn again for it.
struct ObservationScope<Content: View>: View {
    let content: () -> Content

    init(@ViewBuilder _ content: @escaping () -> Content) {
        self.content = content
    }

    var body: some View {
        content()
    }
}
