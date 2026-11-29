import Foundation
import MCProtocol

/// The notes group holds no tools of its own: `propose_note` (with its kind, reason and scope)
/// is the memory group's (`MemoryTools`). The card it returns is saved only by the user's
/// click, which sends `addSupervisorNote`.
enum NoteTools {
    static let group = SupervisorToolGroup(name: "notes", tools: [], guidance: "")
}
