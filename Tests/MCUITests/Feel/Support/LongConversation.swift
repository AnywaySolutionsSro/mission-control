import Foundation
import MCProtocol
@testable import MCUI

/// A conversation at the size the budgets are stated for (spec §8a.2): up to the item cap,
/// with one reply still streaming at its end.
@MainActor
enum LongConversation {
    typealias F = TimelineFixtures

    /// The session the model watches.
    static let sessionId = "a"
    static let otherSessionId = "b"
    static let sessions = [
        Fixtures.session(sessionId, project: "atelier", status: .working, age: 5, task: "Ship the gallery grid"),
        Fixtures.session(otherSessionId, project: "docs-site", status: .working, age: 9, task: "Rewrite the guide"),
    ]

    /// What the streaming reply starts with: closed blocks of several kinds.
    static let opening = """
    # Gallery grid

    The grid now reserves each tile's size, so nothing shifts while images load.

    - `GalleryGrid.vue` sets `aspect-ratio`
    - `Tile.vue` keeps its placeholder

    ```swift
    let columns = max(1, Int(width / 240))
    ```

    Next I am checking the breakpoints
    """

    /// `count` items: user and assistant messages and tool calls in turn, the last one the
    /// streaming reply `streaming`. `textBytes` pads every message to that size.
    static func items(_ count: Int, streaming: String, textBytes: Int? = nil) -> [TimelineItem] {
        let body = F.long(count: count - 1).map { item -> TimelineItem in
            guard let textBytes else { return item }
            switch item.kind {
            case .userMessage(let text): return F.user(item.id, 0, padded(text, to: textBytes))
            case .assistantText(let text): return F.assistant(item.id, 0, padded(text, to: textBytes))
            default: return F.user(item.id, 0, padded("", to: textBytes))
            }
        }
        return body + [F.assistant(streaming, TimeInterval(count * 3), opening)]
    }

    static func padded(_ text: String, to bytes: Int) -> String {
        text + String(repeating: "x", count: max(0, bytes - text.utf8.count))
    }

    /// A connected model that shows and watches `sessionId`, holding `items` items. Its
    /// clock is `clock`; `frames` set, it holds updates per frame and the test ends frames.
    static func model(
        items count: Int, streaming: String = "m-last", textBytes: Int? = nil,
        clock: FeelClock = FeelClock(), frames: ManualFrames? = nil
    ) -> AppModel {
        let model = AppModel(now: clock.now, clock: { clock.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: sessions, pending: [])))
        model.show(.sessions)
        model.select(session: sessionId)
        model.apply(.timeline(sessionId: sessionId, items: items(count, streaming: streaming, textBytes: textBytes), reset: true))
        if let frames {
            model.timelineFlow.isCoalescing = true
            model.timelineFlow.schedule = frames.schedule
        }
        return model
    }

    /// The streaming reply's text in `model`.
    static func text(of id: String, in model: AppModel) -> String {
        for case .assistant(id, _, let text) in model.timeline(for: sessionId).visibleRows.reversed() {
            return text
        }
        return ""
    }

    /// The streaming reply `id`, `more` longer than `model` holds it.
    static func grow(_ id: String, by more: String, in model: AppModel) -> TimelineItem {
        F.assistant(id, 0, text(of: id, in: model) + more)
    }

    /// 2 000 characters per second for one frame: 33 characters of prose.
    static func delta(_ frame: Int) -> String {
        let words = " and the tile at breakpoint \(frame) holds"
        return String(words.prefix(33)).padding(toLength: 33, withPad: ".", startingAt: 0)
    }
}
