import Foundation
import MCProtocol

/// "Don't suggest this again" (spec §17.3): mutes per subject or per kind, listed and
/// reversible in Settings. The kind is stored as its raw text, so a mute a newer host made
/// for a kind this version does not know can still be listed and removed.
extension SuggestionStore {
    /// Mutes one subject of `kind`, or (nil or empty) the whole kind.
    func mute(kind: Suggestion.Kind, subject: String?) throws {
        try store.withDatabase { db in
            try db.execute(
                "INSERT OR IGNORE INTO supervisor_suggestion_mutes (kind, subject) VALUES (?, ?)",
                [.text(kind.rawValue), .text(subject ?? "")])
        }
    }

    /// Undoes `mute(kind:subject:)`.
    func unmute(kind: Suggestion.Kind, subject: String?) throws {
        try unmute(rawKind: kind.rawValue, subject: subject)
    }

    /// Undoes a mute by its stored kind text, as `rawMutes()` lists it.
    func unmute(rawKind: String, subject: String?) throws {
        try store.withDatabase { db in
            try db.execute(
                "DELETE FROM supervisor_suggestion_mutes WHERE kind = ? AND subject = ?",
                [.text(rawKind), .text(subject ?? "")])
        }
    }

    /// Every mute, by kind then subject; a whole-kind mute has a nil subject and comes first.
    /// A kind this version does not know reads as `.unknown`.
    func mutes() throws -> [(kind: Suggestion.Kind, subject: String?)] {
        try rawMutes().map { (Suggestion.Kind(rawValue: $0.kind) ?? .unknown, $0.subject) }
    }

    /// Every mute with its kind as stored.
    func rawMutes() throws -> [(kind: String, subject: String?)] {
        try store.withDatabase { db in
            try db.query("SELECT kind, subject FROM supervisor_suggestion_mutes ORDER BY kind, subject") { row in
                let subject = try row.text(1)
                return (try row.text(0), subject.isEmpty ? nil : subject)
            }
        }
    }
}
