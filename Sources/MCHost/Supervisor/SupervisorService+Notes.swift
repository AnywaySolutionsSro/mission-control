import Foundation
import MCProtocol

/// The notes the user saved for a project, shown on its page. Kept by `SupervisorNotesStore`
/// in the host's store; runs read them with their kinds and dates through `memoryPart` and
/// `memoryNotes` (`SupervisorService+Runs.swift`).
extension SupervisorService {
    /// The project's notes for its page, oldest first. None when the store cannot be read
    /// (logged): the page still opens.
    func notes(projectPath: String) -> [SupervisorNote] {
        do {
            return try SupervisorNotesStore(store: sessions).notes(projectPath: projectPath)
        } catch {
            log("supervisor: cannot read the notes: \(error)")
            return []
        }
    }

    /// Saves a note for a listed project, as a project fact, through the kinds-aware `add`: a
    /// text that looks like a credential (`SupervisorNotesStore.looksSecret`) is refused,
    /// whoever sends it. On success nothing is returned and every client on the project page
    /// gets its new state; otherwise the one error says why. A note that was saved but whose
    /// state cannot be read is reported as a store failure.
    func addNote(_ text: String, projectPath: String) async -> [ServerMessage] {
        guard await project(projectPath) != nil else { return [.error(HostErrorText.unknownProject)] }
        do {
            _ = try SupervisorNotesStore(store: sessions).add(
                text, kind: .fact, reason: nil, scope: projectPath, source: nil, id: UUID(), at: clock())
        } catch let failure as SupervisorNotesStore.Failure {
            return [.error(Self.message(for: failure))]
        } catch let failure as SupervisorNotesStore.MemoryFailure {
            return [.error(Self.message(for: failure))]
        } catch {
            log("supervisor: cannot save a note: \(error)")
            return [.error(HostErrorText.storeFailure)]
        }
        return pushState(projectPath) ? [] : [.error(HostErrorText.storeFailure)]
    }

    /// Deletes one of a listed project's notes, or (`SupervisorNotesStore.globalScope`) a
    /// global note, then pushes the scope's notes like `addNote` (`pushNotes`).
    func deleteNote(_ id: UUID, projectPath: String) async -> [ServerMessage] {
        let isGlobal = projectPath == SupervisorNotesStore.globalScope
        if !isGlobal, await project(projectPath) == nil { return [.error(HostErrorText.unknownProject)] }
        do {
            guard try SupervisorNotesStore(store: sessions).delete(id, projectPath: projectPath) else {
                return [.error("unknown note")]
            }
        } catch {
            log("supervisor: cannot delete a note: \(error)")
            return [.error(HostErrorText.storeFailure)]
        }
        guard !isGlobal else {
            pushNotes(of: projectPath)
            return []
        }
        return pushState(projectPath) ? [] : [.error(HostErrorText.storeFailure)]
    }

    /// "that looks like a secret", as `propose_note` refuses it; the other two do not arise
    /// for a project fact but read as what they are.
    static func message(for failure: SupervisorNotesStore.MemoryFailure) -> String {
        switch failure {
        case .secret: MemoryTools.secretRefusal
        case .needsReason: "a decision needs its reason"
        case .unknownNote: "unknown note"
        }
    }

    static func message(for failure: SupervisorNotesStore.Failure) -> String {
        switch failure {
        case .empty: "empty note"
        case .full: "this project already has \(SupervisorNoteLimits.maxNotes) notes"
        case .duplicate: "that note is already saved"
        }
    }
}
