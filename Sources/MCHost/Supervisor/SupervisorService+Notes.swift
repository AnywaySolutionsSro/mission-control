import Foundation
import MCProtocol

/// The notes the user saved for a project, shown on its page and given to every run of it
/// (`SupervisorPrompts.withNotes`). Kept by `SupervisorNotesStore` in the host's store.
extension SupervisorService {
    /// The project's notes, oldest first. None when the store cannot be read (logged).
    func notes(projectPath: String) -> [SupervisorNote] {
        do {
            return try SupervisorNotesStore(store: sessions).notes(projectPath: projectPath)
        } catch {
            log("supervisor: cannot read the notes: \(error)")
            return []
        }
    }

    /// Saves a note for a listed project. On success nothing is returned and every client on
    /// the project page gets its new state; otherwise the one error says why.
    func addNote(_ text: String, projectPath: String) async -> [ServerMessage] {
        guard await project(projectPath) != nil else { return [.error("unknown project")] }
        do {
            _ = try SupervisorNotesStore(store: sessions).add(text, projectPath: projectPath, id: UUID(), at: clock())
        } catch let failure as SupervisorNotesStore.Failure {
            return [.error(Self.message(for: failure))]
        } catch {
            log("supervisor: cannot save a note: \(error)")
            return [.error("store failure")]
        }
        return pushState(of: projectPath)
    }

    /// Deletes one of a listed project's notes, then pushes the project's state like `addNote`.
    func deleteNote(_ id: UUID, projectPath: String) async -> [ServerMessage] {
        guard await project(projectPath) != nil else { return [.error("unknown project")] }
        do {
            guard try SupervisorNotesStore(store: sessions).delete(id, projectPath: projectPath) else {
                return [.error("unknown note")]
            }
        } catch {
            log("supervisor: cannot delete a note: \(error)")
            return [.error("store failure")]
        }
        return pushState(of: projectPath)
    }

    static func message(for failure: SupervisorNotesStore.Failure) -> String {
        switch failure {
        case .empty: "empty note"
        case .full: "this project already has \(SupervisorNoteLimits.maxNotes) notes"
        case .duplicate: "that note is already saved"
        }
    }

    /// Sends the project's state to its subscribers. A state that cannot be read is reported
    /// as a store failure, though the change itself was kept.
    private func pushState(of projectPath: String) -> [ServerMessage] {
        do {
            broadcast(.projectState(try state(of: projectPath)), to: projectPath)
            return []
        } catch {
            log("supervisor: cannot read a project's state: \(error)")
            return [.error("store failure")]
        }
    }
}
