import Foundation
import MCProtocol

/// One row of the suggestions feed, built once when the feed arrives (never in a view's
/// `body`). Everything shown is cleaned and bounded here: the host built the text from
/// validated values, but an idea's text is the model's, and the wire is never trusted.
public struct SuggestionRowModel: Identifiable, Equatable, Sendable {
    /// Display limits, in Characters.
    enum Limits {
        static let title = 120
        static let detail = 240
        static let figures = 300
        static let command = 400
        static let subject = 160
    }

    /// What the row's button (and Return) does.
    public enum Action: Equatable, Sendable {
        /// Runs the host's one fixed update; the exact command is shown before it is sent.
        case run(command: String)
        /// A command the user runs themselves (a cask): Return copies it.
        case copy(command: String)
        case agent(AgentKind)
        case softwareUpdate
        case cleanup
        /// Opens the Doctor with this first message, which the user sends.
        case doctor(prompt: String)
        case idea(UUID)
        case none
        /// A command that cannot be shown exactly as it would run (a hidden character, a
        /// space inside an argument, too long): nothing is offered.
        case notExact
    }

    public let id: String
    public let kind: Suggestion.Kind
    /// The subject as sent: a mute names it exactly.
    public let subject: String
    public let projectPath: String?
    /// The facts the card shows: an update sends them back, and nothing runs unless they still hold.
    public let facts: String
    public let title: String
    public let detail: String
    /// The host's figures under a weekly briefing (`Suggestion.briefingParts`), shown on their
    /// own line with the app's own label; nil for every other row.
    public let figures: String?
    public let kindLabel: String
    public let symbol: String
    public let urgency: Suggestion.Urgency
    public let firstSeen: Date
    public let action: Action

    public init(_ item: Suggestion) {
        id = item.id
        kind = item.kind
        subject = item.subject
        projectPath = item.projectPath
        facts = item.facts
        title = CardText.plain(item.title, maxLength: Limits.title)
        let parts = item.briefingParts
        detail = CardText.plain(parts.text, maxLength: Limits.detail)
        figures = parts.figures.map { CardText.plain($0, maxLength: Limits.figures) }
        kindLabel = Self.label(item.kind)
        symbol = Self.symbol(item.kind)
        urgency = item.urgency
        firstSeen = item.firstSeen
        action = Self.action(item.action)
    }

    /// The button's title, or nil for a row with nothing to do.
    public var actionTitle: String? {
        switch action {
        case .run, .agent: "Update…"
        case .copy: "Copy Command"
        case .softwareUpdate: "Open Software Update"
        case .cleanup: "Review Clean-up"
        case .doctor: "Open Doctor"
        case .idea: "Open Idea"
        case .none, .notExact: nil
        }
    }

    /// Return asks twice: the first shows what will happen, the second does it.
    public var asksFirst: Bool {
        switch action {
        case .run, .agent: true
        default: false
        }
    }

    /// The exact command a run or copy shows.
    public var command: String? {
        switch action {
        case .run(let command), .copy(let command): command
        default: nil
        }
    }

    /// What "Don't suggest this again" mutes: a project's ideas by its path, anything else by
    /// its subject. Nil when there is nothing to name (an idea with no project, an unknown kind).
    public var muteSubject: String? {
        guard kind != .unknown else { return nil }
        return kind == .idea ? projectPath : subject
    }

    public var canMute: Bool { kind != .unknown }

    /// "Don't suggest this again" for the row's subject, as its menu says it.
    public var muteSubjectTitle: String {
        kind == .idea ? "Don’t suggest ideas for this project" : "Don’t suggest this again"
    }

    /// "Don't suggest any of these", for the whole kind.
    public var muteKindTitle: String {
        "Don’t suggest any " + Self.plural(kind)
    }

    // MARK: Building

    static func action(_ action: Suggestion.Action) -> Action {
        switch action {
        case .runUpdate(let command): exact(command).map { .run(command: $0) } ?? .notExact
        case .copyCommand(let command): exact(command).map { .copy(command: $0) } ?? .notExact
        case .updateAgent(let agent): agent == .unknown ? .none : .agent(agent)
        case .openSoftwareUpdate: .softwareUpdate
        case .reviewCleanup: .cleanup
        case .openDoctor(let prompt): doctor(prompt)
        case .openIdea(let id): .idea(id)
        case .none: .none
        }
    }

    /// The Doctor's first message, cleaned; nothing to open when it is empty once cleaned.
    static func doctor(_ prompt: String) -> Action {
        let cleaned = SupervisorText.multiline(prompt, maxLength: SupervisorText.Limits.message)
        return cleaned.isEmpty ? .none : .doctor(prompt: cleaned)
    }

    /// The command as one line, only when it reads exactly as it runs: no empty argument, no
    /// argument with white space in it (two arguments would read as one), nothing the
    /// sanitizer hides or changes, and short enough never to be cut.
    static func exact(_ command: [String]) -> String? {
        guard !command.isEmpty, command.count <= 16,
              command.allSatisfy({ !$0.isEmpty && !$0.contains(where: \.isWhitespace) })
        else { return nil }
        let line = command.joined(separator: " ")
        let revealed = CardText.reveal(line, maxLength: Limits.command)
        guard !revealed.hadHiddenCharacters, !revealed.truncated, revealed.text == line else { return nil }
        return line
    }

    static func label(_ kind: Suggestion.Kind) -> String {
        switch kind {
        case .brewFormula: "Homebrew"
        case .brewCask: "Homebrew cask"
        case .npmGlobal: "npm"
        case .pnpmGlobal: "pnpm"
        case .pipUser: "pip"
        case .agentUpdate, .agentUnsupported: "Agent"
        case .macOSUpdate: "macOS"
        case .diskPressure: "Disk"
        case .environment: "Setup"
        case .cleanupReview: "Clean-up"
        case .idea: "Idea"
        case .stepReady: "Next step"
        case .reviewReady: "Review"
        case .briefing: "Briefing"
        case .unknown: "Other"
        }
    }

    static func plural(_ kind: Suggestion.Kind) -> String {
        switch kind {
        case .brewFormula: "Homebrew updates"
        case .brewCask: "Homebrew cask updates"
        case .npmGlobal: "npm updates"
        case .pnpmGlobal: "pnpm updates"
        case .pipUser: "pip updates"
        case .agentUpdate: "agent updates"
        case .agentUnsupported: "agent warnings"
        case .macOSUpdate: "macOS updates"
        case .diskPressure: "disk warnings"
        case .environment: "setup problems"
        case .cleanupReview: "clean-up reminders"
        case .idea: "ideas"
        case .stepReady: "next-step notes"
        case .reviewReady: "review reminders"
        case .briefing: "briefings"
        case .unknown: "other suggestions"
        }
    }

    static func symbol(_ kind: Suggestion.Kind) -> String {
        switch kind {
        case .brewFormula, .brewCask, .npmGlobal, .pnpmGlobal, .pipUser: "shippingbox"
        case .agentUpdate: "arrow.down.circle"
        case .agentUnsupported: "exclamationmark.triangle"
        case .macOSUpdate: "apple.logo"
        case .diskPressure: "internaldrive"
        case .environment: "stethoscope"
        case .cleanupReview: "trash"
        case .idea: "lightbulb"
        case .stepReady: "arrow.forward.circle"
        case .reviewReady: "checklist"
        case .briefing: "sun.horizon"
        case .unknown: "questionmark.circle"
        }
    }
}

/// One "Don't suggest this again", as Settings lists it.
public struct SuggestionMuteRow: Identifiable, Equatable, Sendable {
    public let mute: SuggestionMute
    public let title: String

    public var id: String { mute.kind.rawValue + "\u{0}" + (mute.subject ?? "") }

    public init(_ mute: SuggestionMute) {
        self.mute = mute
        let kind = SuggestionRowModel.plural(mute.kind)
        guard let subject = mute.subject else {
            title = "All " + kind
            return
        }
        let shown = CardText.plain(subject, maxLength: SuggestionRowModel.Limits.subject)
        title = mute.kind == .idea && subject.hasPrefix("/")
            ? "Ideas for " + CardText.projectName(subject) + " (" + shown + ")"
            : SuggestionRowModel.label(mute.kind) + ": " + shown
    }
}
