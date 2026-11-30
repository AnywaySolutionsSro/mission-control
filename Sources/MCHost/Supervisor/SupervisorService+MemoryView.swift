import Foundation
import MCProtocol

/// The memory view's notes (spec §9, "Seeing and editing"): a client that opens it gets every
/// note, the global ones first, then each listed project's, and the whole list again after any
/// note changes (`pushNotes`, which every writer of a note calls). The list is read from the store each time; nothing is cached. A project the
/// host no longer lists is left out, so the view never shows a note it could not delete.
extension SupervisorService {
    /// The subscribers' key of the memory view's clients (no project path looks like it).
    static let memoryKey = "\u{0}memory"

    func handleMemory(_ message: ClientMessage, client: ClientOutbox?) async -> [ServerMessage] {
        guard case .openMemory = message else {
            subscribers[Self.memoryKey]?[client?.id ?? UUID()] = nil
            return []
        }
        guard let client else { return [.error("no client channel")] }
        guard let notes = await allNotes() else { return [.error(HostErrorText.storeFailure)] }
        subscribers[Self.memoryKey, default: [:]][client.id] = client
        if !client.send(MemoryWire.message(notes)) {
            subscribers[Self.memoryKey]?[client.id] = nil
        }
        return []
    }

    /// A note changed (`pushNotes`): the memory view's clients get every note again, once the
    /// projects are listed. Nothing is read when no view is open. Each push reads the store
    /// after its last wait and sends at once, so a later push never carries an older list.
    func schedulePushMemory() {
        guard subscribers[Self.memoryKey]?.isEmpty == false else { return }
        Task { await self.pushMemory() }
    }

    /// Sends every note to the memory view's clients; nothing to read when none is open.
    func pushMemory() async {
        guard subscribers[Self.memoryKey]?.isEmpty == false, let notes = await allNotes() else { return }
        broadcast(MemoryWire.message(notes), to: Self.memoryKey)
    }

    /// The global notes, then each listed project's, in the host's order; nil (logged) when
    /// the store cannot be read. The read happens after the last wait, so a later push never
    /// carries an older list than an earlier one.
    func allNotes() async -> [SupervisorNote]? {
        let paths = await listedProjects().map(\.path)
        do {
            let notes = SupervisorNotesStore(store: sessions)
            return try ([SupervisorNotesStore.globalScope] + paths).flatMap { try notes.memory(projectPath: $0) }
        } catch {
            log("supervisor: cannot read the notes for the memory view: \(error)")
            return nil
        }
    }
}
