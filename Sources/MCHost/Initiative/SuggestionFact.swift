import Foundation
import MCProtocol

/// One finding of an initiative check, before the store gives it an id, a first-seen date
/// and the user's dismissals, snoozes and mutes. Checks build it only from validated values
/// (spec §17.1): package names and versions have passed their patterns.
struct SuggestionFact: Equatable, Sendable {
    let kind: Suggestion.Kind
    let subject: String
    let projectPath: String?
    let title: String
    let detail: String
    let urgency: Suggestion.Urgency
    /// What a dismissal is tied to, e.g. `"14.1.0->14.1.1"`.
    let facts: String
    let action: Suggestion.Action

    /// The id of the suggestion this fact becomes.
    var id: String { Suggestion.id(kind: kind, subject: subject) }
}
