import Foundation
import MCProtocol

/// The notes the user saved for a project, shown on its page and given to every run of it.
extension SupervisorService {
    /// The project's notes, oldest first. None are kept yet: the store arrives with its own task.
    func notes(projectPath: String) -> [SupervisorNote] {
        []
    }
}
