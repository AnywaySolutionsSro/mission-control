import Foundation
import MCProtocol

/// One echo: the client's own user message, drawn before the host has it (spec §8a.1).
struct EchoRow: Equatable {
    let id: String
    /// Sanitized and bounded like any user row.
    let row: TimelineRow
}

/// Echoes: the user's messages drawn the moment they are sent, keyed by `clientId`
/// (`OptimisticEcho`). They are drawn below every row the host sent, oldest first, so a
/// message sent while the agent works stays at the tail while the agent's rows arrive. The
/// host's item with an echo's id removes the echo and is placed where the host's order puts
/// it (`ingest`). An echo is never the watch cursor, is never trimmed, and survives a reset
/// that does not name it; the client removes it otherwise (`removeEchoes`). Every change
/// costs O(echoes), at most `maxEchoes`, never O(rows).
extension TimelineStore {
    /// Echoes held at most; past that the oldest go.
    public static let maxEchoes = SentInputs.perSession

    /// Draws `item` (a user message) as an echo after the others. An id the store holds, or
    /// held before a trim, is never an echo; one already echoed is left as it is.
    public func addEcho(_ item: TimelineItem) {
        guard case .userMessage(let text) = item.kind, !holds(item.id), !isLocal(item.id) else { return }
        let row = TimelineRow.user(id: item.id, at: item.at, text: TimelineText.user(text))
        echoes.append(EchoRow(id: item.id, row: row))
        if echoes.count > Self.maxEchoes {
            echoes.removeFirst(echoes.count - Self.maxEchoes)
        }
        publish()
    }

    /// Removes the echoes among `ids` (other ids are ignored); each counts as an identity change.
    public func removeEchoes(_ ids: Set<String>) {
        let kept = echoes.filter { !ids.contains($0.id) }
        guard kept.count != echoes.count else { return }
        rowIdentityChanges += echoes.count - kept.count
        echoes = kept
        publish()
    }

    /// The row `id` is an echo the host has not confirmed.
    public func isLocal(_ id: String) -> Bool {
        echoes.contains { $0.id == id }
    }

    /// The ids of the echoes held, oldest first.
    public var echoIds: [String] {
        echoes.map(\.id)
    }

    /// The host sent the item `id`: its echo, if any, goes without counting a change.
    /// True when there was one.
    func dropEcho(_ id: String) -> Bool {
        guard let index = echoes.firstIndex(where: { $0.id == id }) else { return false }
        echoes.remove(at: index)
        return true
    }
}
