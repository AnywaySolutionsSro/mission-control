import Foundation
import MCProtocol
import Synchronization
@testable import MCHost

/// The client side of the host soak: one watcher of the session's timeline that keeps what
/// it is sent as a client does (by id, in the order rows first came; a `reset` replaces
/// everything; an append grows a row it holds). It notes every row it ever saw in its final
/// form, so a row that was evicted from the window later still counts as delivered.
final class SoakClient: Sendable {
    private struct State {
        var rows: [String: TimelineItem] = [:]
        var order: [String] = []
        /// Ids whose final version reached the client at least once.
        var delivered: Set<String> = []
        /// Appends to a row the client did not hold at that length.
        var badAppends = 0
        var messages = 0
        /// Text the client was sent: items' text in full and appends' new text.
        var textBytes = 0
    }

    let id = UUID()
    private let state = Mutex(State())
    /// What the final version of a row the agent wrote is.
    enum Final: Sendable {
        /// Exactly this.
        case kind(TimelineItem.Kind)
        /// A tool call that is no longer running.
        case finishedTool
    }

    /// The final version of each row the agent wrote, by id.
    private let expected = Mutex<[String: Final]>([:])

    var client: TimelineClient {
        TimelineClient(id: id, appends: true) { [self] message in
            receive(message)
            return true
        }
    }

    /// The row the agent's script ends with for `id`.
    func expect(_ id: String, _ final: Final) {
        expected.withLock { $0[id] = final }
    }

    /// The id of the newest row held: what a client asks after when it watches again.
    var lastId: String? { state.withLock { $0.order.last } }
    var messages: Int { state.withLock { $0.messages } }
    var badAppends: Int { state.withLock { $0.badAppends } }
    var textBytes: Int { state.withLock { $0.textBytes } }

    /// Rows the agent wrote whose final version never reached the client.
    var lost: [String] {
        let wanted = expected.withLock { $0 }
        return state.withLock { state in wanted.keys.filter { !state.delivered.contains($0) }.sorted() }
    }

    /// Rows held twice: the same text under more than one id (a replay that named a row
    /// anew), or rows the script never wrote (a stray notice, a fragment).
    var duplicated: [String] {
        let wanted = expected.withLock { $0 }
        return state.withLock { state in
            var seen: [String: Int] = [:]
            for id in state.order { seen[Self.identity(of: state.rows[id]!), default: 0] += 1 }
            let doubled = state.order.filter { seen[Self.identity(of: state.rows[$0]!)]! > 1 }
            let stray = state.order.filter { wanted[$0] == nil }
            return doubled + stray
        }
    }

    /// A message by its text (the load's tags make each one unique); anything else by id.
    private static func identity(of item: TimelineItem) -> String {
        switch item.kind {
        case .userMessage(let text), .assistantText(let text), .notice(let text): "text:" + String(text.prefix(40))
        case .toolCall, .plan, .unknown: "id:" + item.id
        }
    }

    private func receive(_ message: ServerMessage) {
        let wanted = expected.withLock { $0 }
        state.withLock { state in
            state.messages += 1
            switch message {
            case .timeline(_, let items, let reset):
                if reset {
                    state.rows = [:]
                    state.order = []
                }
                for item in items {
                    state.textBytes += item.kind.appendableText?.utf8.count ?? 0
                    Self.store(item, in: &state, wanted: wanted)
                }
            case .timelineAppend(_, let itemId, let offset, let text):
                state.textBytes += text.utf8.count
                guard let held = state.rows[itemId], let before = held.kind.appendableText,
                      before.unicodeScalars.count == offset, let grown = held.kind.withAppendableText(before + text)
                else { return state.badAppends += 1 }
                Self.store(TimelineItem(id: itemId, at: held.at, kind: grown), in: &state, wanted: wanted)
            default:
                break
            }
        }
    }

    private static func store(_ item: TimelineItem, in state: inout State, wanted: [String: Final]) {
        if state.rows.updateValue(item, forKey: item.id) == nil { state.order.append(item.id) }
        if let final = wanted[item.id], isFinal(item.kind, final) { state.delivered.insert(item.id) }
    }

    private static func isFinal(_ kind: TimelineItem.Kind, _ final: Final) -> Bool {
        switch (final, kind) {
        case (.kind(let wanted), _): kind == wanted
        case (.finishedTool, .toolCall(let call)): call.status != .running
        case (.finishedTool, _): false
        }
    }
}
