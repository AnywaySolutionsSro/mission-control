import Foundation
import Observation
@testable import MCUI

/// Which of the model's observed surfaces changed since the probe was made: each surface is
/// read once under observation tracking, and the first change of it is noted.
@MainActor
final class InvalidationProbe {
    enum Surface: Hashable {
        case draft(String), timeline(String)
        case sessions, sentInputs, drafts, mentions, caretRequest, picker, selection, cards
    }

    private(set) var changed: Set<Surface> = []

    init(_ model: AppModel, sessions: [String]) {
        let surfaces: [Surface] = sessions.flatMap { [Surface.draft($0), .timeline($0)] }
            + [.sessions, .sentInputs, .drafts, .mentions, .caretRequest, .picker, .selection, .cards]
        for surface in surfaces {
            withObservationTracking {
                Self.read(surface, of: model)
            } onChange: { [weak self] in
                MainActor.assumeIsolated { _ = self?.changed.insert(surface) }
            }
        }
    }

    private static func read(_ surface: Surface, of model: AppModel) {
        switch surface {
        case .draft(let id): _ = model.draft(for: id)
        case .timeline(let id): _ = model.timelines[id]?.visibleRows
        case .sessions: _ = model.sessions
        case .sentInputs: _ = model.sentInputs
        case .drafts: _ = model.composerDrafts
        case .mentions: _ = model.composerMentions
        case .caretRequest: _ = model.composerCaretRequest
        case .picker: _ = model.mentionPicker
        case .selection: _ = model.selection
        case .cards: _ = model.cards
        }
    }
}
