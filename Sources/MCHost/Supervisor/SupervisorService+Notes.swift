import Foundation
import MCProtocol

/// The notes the user saved for a project, shown on its page and given to every run of it
/// (`SupervisorPrompts.withNotes`). Kept by `SupervisorNotesStore` in the host's store.
extension SupervisorService {
    /// The project's notes for its page, oldest first. None when the store cannot be read
    /// (logged): the page still opens. A run reads them with `storedNotes` instead.
    func notes(projectPath: String) -> [SupervisorNote] {
        do {
            return try storedNotes(projectPath: projectPath)
        } catch {
            log("supervisor: cannot read the notes: \(error)")
            return []
        }
    }

    /// The project's notes, oldest first; throws when the store cannot be read, so a run
    /// fails rather than going ahead without the user's notes.
    func storedNotes(projectPath: String) throws -> [SupervisorNote] {
        try SupervisorNotesStore(store: sessions).notes(projectPath: projectPath)
    }

    /// Saves a note for a listed project. On success nothing is returned and every client on
    /// the project page gets its new state; otherwise the one error says why. A note that was
    /// saved but whose state cannot be read is reported as a store failure.
    func addNote(_ text: String, projectPath: String) async -> [ServerMessage] {
        guard await project(projectPath) != nil else { return [.error(HostErrorText.unknownProject)] }
        do {
            _ = try SupervisorNotesStore(store: sessions).add(text, projectPath: projectPath, id: UUID(), at: clock())
        } catch let failure as SupervisorNotesStore.Failure {
            return [.error(Self.message(for: failure))]
        } catch {
            log("supervisor: cannot save a note: \(error)")
            return [.error(HostErrorText.storeFailure)]
        }
        return pushState(projectPath) ? [] : [.error(HostErrorText.storeFailure)]
    }

    /// Deletes one of a listed project's notes, then pushes the project's state like `addNote`.
    func deleteNote(_ id: UUID, projectPath: String) async -> [ServerMessage] {
        guard await project(projectPath) != nil else { return [.error(HostErrorText.unknownProject)] }
        do {
            guard try SupervisorNotesStore(store: sessions).delete(id, projectPath: projectPath) else {
                return [.error("unknown note")]
            }
        } catch {
            log("supervisor: cannot delete a note: \(error)")
            return [.error(HostErrorText.storeFailure)]
        }
        return pushState(projectPath) ? [] : [.error(HostErrorText.storeFailure)]
    }

    static func message(for failure: SupervisorNotesStore.Failure) -> String {
        switch failure {
        case .empty: "empty note"
        case .full: "this project already has \(SupervisorNoteLimits.maxNotes) notes"
        case .duplicate: "that note is already saved"
        }
    }
}
