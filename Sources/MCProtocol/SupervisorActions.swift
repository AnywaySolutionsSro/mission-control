import Foundation

/// What a session-control proposal (`ThreadAction.sessionControl`) would do to a session once
/// the user clicks. Encoded as `{"<case>":{...}}`; a control this version does not know fails
/// to decode, and the message carrying it then reads as having no action.
public enum SessionControl: Codable, Sendable, Hashable {
    /// Stop what the session is doing now.
    case interrupt
    /// Compact the session's context, with optional instructions for the summary.
    case compact(instructions: String?)
    /// Change the session's model or effort (nil leaves that one as it is).
    case setModel(model: String?, effort: String?)
    /// Stop one of the session's background tasks.
    case stopTask(id: String)
    /// Resume a session that ended.
    case resume
}

/// A short fact the user saved for one project, which every later run of that project is
/// shown (fenced, as context, not as orders). Only the user's click creates one.
public struct SupervisorNote: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public let projectPath: String
    /// One paragraph, at most `SupervisorNoteLimits.maxBytes` bytes once cleaned by the host.
    public let text: String
    public let createdAt: Date

    public init(id: UUID, projectPath: String, text: String, createdAt: Date) {
        self.id = id
        self.projectPath = projectPath
        self.text = text
        self.createdAt = createdAt
    }
}

/// The bounds of a project's notes.
public enum SupervisorNoteLimits {
    /// Notes one project may keep.
    public static let maxNotes = 20
    /// UTF-8 bytes of one note.
    public static let maxBytes = 500
}
