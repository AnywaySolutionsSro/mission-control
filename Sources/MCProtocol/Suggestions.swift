import Foundation

/// One item of the supervisor's quiet suggestions feed (spec §17): an outdated package, an
/// agent or macOS update, disk pressure, an environment problem, clean-up to review or an
/// idea. The host builds every field from validated check output; an idea's text is the
/// model's, sanitized as everywhere else.
public struct Suggestion: Codable, Sendable, Hashable, Identifiable {
    /// What the item is about. A kind this version does not know reads as `.unknown`.
    public enum Kind: String, LenientEnum {
        case brewFormula, brewCask, npmGlobal, pnpmGlobal, pipUser, agentUpdate, agentUnsupported
        case macOSUpdate, diskPressure, environment, cleanupReview, idea
        /// What a wake found for a goal the user follows (assistant spec §8.5): the next step is
        /// ready, or a step's work waits for the user's review. The subject is the goal's id.
        case stepReady, reviewReady
        /// The daily or weekly briefing (assistant spec §8.5). The subject is `daily` or `weekly`.
        case briefing
        case unknown
        public static let fallback = Kind.unknown
    }

    /// How soon the user should look. Ordered `info < soon < urgent`; a value this version
    /// does not know reads as `.info`, the quietest.
    public enum Urgency: String, LenientEnum, Comparable {
        case info, soon, urgent
        public static let fallback = Urgency.info

        public static func < (lhs: Urgency, rhs: Urgency) -> Bool {
            allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
        }
    }

    /// What the card's button does. Nothing runs until the user clicks; `runUpdate` is one
    /// fixed argument array, re-checked by the host at the click (spec §17.4).
    public enum Action: Codable, Sendable, Hashable {
        case runUpdate(command: [String])
        /// A command the user runs themselves (a cask may ask for an administrator password).
        case copyCommand([String])
        case updateAgent(AgentKind)
        case openSoftwareUpdate
        case reviewCleanup
        /// Opens the Doctor with `prompt` as the first message; the user sends it.
        case openDoctor(prompt: String)
        case openIdea(UUID)
        case none

        private enum CodingKeys: String, CodingKey { case type, command, agent, prompt, id }

        /// A type this version does not know, a known type with a malformed payload, or an
        /// agent this version does not know reads as `.none`: an action is never guessed.
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let type = (try? container.decode(String.self, forKey: .type)) ?? ""
            self = Self.decode(type: type, from: container) ?? .none
        }

        private static func decode(type: String, from container: KeyedDecodingContainer<CodingKeys>) -> Action? {
            switch type {
            case "runUpdate": (try? container.decode([String].self, forKey: .command)).map { .runUpdate(command: $0) }
            case "copyCommand": (try? container.decode([String].self, forKey: .command)).map { .copyCommand($0) }
            // An agent this version does not know cannot be updated.
            case "updateAgent":
                (try? container.decode(AgentKind.self, forKey: .agent)).flatMap { $0 == .unknown ? nil : .updateAgent($0) }
            case "openSoftwareUpdate": .openSoftwareUpdate
            case "reviewCleanup": .reviewCleanup
            case "openDoctor": (try? container.decode(String.self, forKey: .prompt)).map { .openDoctor(prompt: $0) }
            case "openIdea": (try? container.decode(UUID.self, forKey: .id)).map { .openIdea($0) }
            default: nil
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .runUpdate(let command):
                try container.encode("runUpdate", forKey: .type)
                try container.encode(command, forKey: .command)
            case .copyCommand(let command):
                try container.encode("copyCommand", forKey: .type)
                try container.encode(command, forKey: .command)
            case .updateAgent(let agent):
                try container.encode("updateAgent", forKey: .type)
                try container.encode(agent, forKey: .agent)
            case .openSoftwareUpdate: try container.encode("openSoftwareUpdate", forKey: .type)
            case .reviewCleanup: try container.encode("reviewCleanup", forKey: .type)
            case .openDoctor(let prompt):
                try container.encode("openDoctor", forKey: .type)
                try container.encode(prompt, forKey: .prompt)
            case .openIdea(let id):
                try container.encode("openIdea", forKey: .type)
                try container.encode(id, forKey: .id)
            case .none: try container.encode("none", forKey: .type)
            }
        }
    }

    /// `"<kind>:<subject>"`, e.g. `"brewFormula:ripgrep"` (`Suggestion.id(kind:subject:)`).
    public let id: String
    public let kind: Kind
    /// The package, update, volume or problem the item is about.
    public let subject: String
    /// The project the item belongs to (ideas, environment problems), or nil for the machine.
    public let projectPath: String?
    public let title: String
    public let detail: String
    public let urgency: Urgency
    /// What a dismissal is tied to, e.g. `"14.1.0->14.1.1"`: the item returns when it changes.
    public let facts: String
    public let action: Action
    /// When a check first reported the item.
    public let firstSeen: Date

    public init(
        id: String, kind: Kind, subject: String, projectPath: String?, title: String, detail: String,
        urgency: Urgency, facts: String, action: Action, firstSeen: Date
    ) {
        self.id = id
        self.kind = kind
        self.subject = subject
        self.projectPath = projectPath
        self.title = title
        self.detail = detail
        self.urgency = urgency
        self.facts = facts
        self.action = action
        self.firstSeen = firstSeen
    }

    /// The id of the item about `subject` of `kind`.
    public static func id(kind: Kind, subject: String) -> String {
        "\(kind.rawValue):\(subject)"
    }
}
