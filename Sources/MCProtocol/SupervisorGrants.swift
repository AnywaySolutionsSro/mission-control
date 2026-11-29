import Foundation

/// A standing grant: what the user let the Supervisor do without a click per action, in one
/// project, until it expires. Outside `Limits` none exists, built or decoded.
public struct SupervisorGrant: Codable, Sendable, Hashable, Identifiable {
    public enum Limits {
        public static let sessions = 1...6
        public static let messagesPerHour = 1...12
        /// The longest a grant may last: 8 hours.
        public static let maxDurationSeconds = 8 * 3_600
        public static let defaultDurationSeconds = 2 * 3_600
    }

    public enum Scope: Codable, Sendable, Hashable {
        /// Start sessions from its own briefs.
        case startSessions(max: Int, modes: Set<PermissionMode>, worktreeOnly: Bool)
        /// Send text to sessions it started.
        case messageOwnSessions(maxPerHour: Int)
        /// Interrupt or compact those same sessions.
        case controlOwnSessions

        /// Whether the counts are inside `Limits` and the modes are some of `SessionBrief.allowedModes`.
        public var isWithinLimits: Bool {
            switch self {
            case .startSessions(let max, let modes, _):
                Limits.sessions.contains(max) && !modes.isEmpty && modes.isSubset(of: SessionBrief.allowedModes)
            case .messageOwnSessions(let maxPerHour): Limits.messagesPerHour.contains(maxPerHour)
            case .controlOwnSessions: true
            }
        }

        private enum Case: String, CodingKey {
            case startSessions, messageOwnSessions, controlOwnSessions
        }

        private enum Fields: String, CodingKey {
            case max, modes, worktreeOnly, maxPerHour
        }

        /// One named case. Modes are read by their exact names; a scope this version does not
        /// know, an unknown mode or a scope outside `Limits` does not decode.
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Case.self)
            guard container.allKeys.count == 1, let kind = container.allKeys.first else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not one known scope"))
            }
            let fields = try container.nestedContainer(keyedBy: Fields.self, forKey: kind)
            switch kind {
            case .startSessions:
                let modes = try fields.decode([String].self, forKey: .modes).map(PermissionMode.init(rawValue:))
                guard modes.count <= PermissionMode.allCases.count, !modes.contains(nil) else {
                    throw DecodingError.dataCorruptedError(forKey: .modes, in: fields, debugDescription: "unknown mode")
                }
                self = .startSessions(
                    max: try fields.decode(Int.self, forKey: .max), modes: Set(modes.compactMap { $0 }),
                    worktreeOnly: try fields.decode(Bool.self, forKey: .worktreeOnly))
            case .messageOwnSessions:
                self = .messageOwnSessions(maxPerHour: try fields.decode(Int.self, forKey: .maxPerHour))
            case .controlOwnSessions:
                self = .controlOwnSessions
            }
            guard isWithinLimits else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "a scope outside its limits"))
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: Case.self)
            switch self {
            case .startSessions(let max, let modes, let worktreeOnly):
                var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .startSessions)
                try fields.encode(max, forKey: .max)
                try fields.encode(modes.map(\.rawValue).sorted(), forKey: .modes)
                try fields.encode(worktreeOnly, forKey: .worktreeOnly)
            case .messageOwnSessions(let maxPerHour):
                var fields = container.nestedContainer(keyedBy: Fields.self, forKey: .messageOwnSessions)
                try fields.encode(maxPerHour, forKey: .maxPerHour)
            case .controlOwnSessions:
                _ = container.nestedContainer(keyedBy: Fields.self, forKey: .controlOwnSessions)
            }
        }
    }

    public let id: UUID
    public let scope: Scope
    /// Exactly one project.
    public let projectPath: String
    /// The goal it was given for, if any.
    public let goalId: UUID?
    public let createdAt: Date
    public let expiresAt: Date
    /// How often it was used, as the host counted.
    public let uses: Int
    public let revokedAt: Date?

    /// Nil for a scope outside `Limits`, a project path that is empty or over `BoardLimits.pathBytes`, a negative count, or an expiry that is
    /// not after `createdAt` and at most `Limits.maxDurationSeconds` later.
    public init?(
        id: UUID, scope: Scope, projectPath: String, goalId: UUID?, createdAt: Date, expiresAt: Date, uses: Int,
        revokedAt: Date?
    ) {
        let life = expiresAt.timeIntervalSince(createdAt)
        guard scope.isWithinLimits, AssistantLimits.isPath(projectPath), uses >= 0, life > 0,
              life <= Double(Limits.maxDurationSeconds) else { return nil }
        self.id = id
        self.scope = scope
        self.projectPath = projectPath
        self.goalId = goalId
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.uses = uses
        self.revokedAt = revokedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, scope, projectPath, goalId, createdAt, expiresAt, uses, revokedAt
    }

    /// A grant the initializer refuses does not decode.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let grant = SupervisorGrant(
            id: try container.decode(UUID.self, forKey: .id), scope: try container.decode(Scope.self, forKey: .scope),
            projectPath: try container.decode(String.self, forKey: .projectPath),
            goalId: try container.decodeIfPresent(UUID.self, forKey: .goalId),
            createdAt: try container.decode(Date.self, forKey: .createdAt),
            expiresAt: try container.decode(Date.self, forKey: .expiresAt), uses: try container.decode(Int.self, forKey: .uses),
            revokedAt: try container.decodeIfPresent(Date.self, forKey: .revokedAt))
        else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "a grant outside its limits"))
        }
        self = grant
    }
}

/// A grant as proposed or as the user fills it in, before the host gives it an id and times.
public struct GrantDraft: Codable, Sendable, Hashable {
    public let scope: SupervisorGrant.Scope
    public let projectPath: String
    public let goalId: UUID?
    /// How long it lasts once given: 1 to `SupervisorGrant.Limits.maxDurationSeconds`.
    public let durationSeconds: Int

    /// Nil for a scope outside its limits, a project path that is empty or over `BoardLimits.pathBytes`, or a duration outside 1 second to 8 hours.
    public init?(scope: SupervisorGrant.Scope, projectPath: String, goalId: UUID? = nil, durationSeconds: Int) {
        guard scope.isWithinLimits, AssistantLimits.isPath(projectPath),
              (1...SupervisorGrant.Limits.maxDurationSeconds).contains(durationSeconds) else { return nil }
        self.scope = scope
        self.projectPath = projectPath
        self.goalId = goalId
        self.durationSeconds = durationSeconds
    }

    private enum CodingKeys: String, CodingKey {
        case scope, projectPath, goalId, durationSeconds
    }

    /// A draft the initializer refuses does not decode.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let draft = GrantDraft(
            scope: try container.decode(SupervisorGrant.Scope.self, forKey: .scope),
            projectPath: try container.decode(String.self, forKey: .projectPath),
            goalId: try container.decodeIfPresent(UUID.self, forKey: .goalId),
            durationSeconds: try container.decode(Int.self, forKey: .durationSeconds))
        else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "a grant outside its limits"))
        }
        self = draft
    }
}
