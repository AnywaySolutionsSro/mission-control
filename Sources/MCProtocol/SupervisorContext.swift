import Foundation

/// What the user is looking at when they write to the supervisor from the panel available
/// everywhere: the area, the item and a bounded excerpt of what is on screen.
///
/// Every string in here was shown to the user from untrusted sources (commands, transcripts,
/// repository content, model output). It is made inert and bounded whenever a context is
/// made, decoded included, so neither side ever holds an unbounded or hidden-scalar one; the
/// host re-checks the project, session and decision against what it knows, and fences the
/// excerpt as untrusted data in the prompt.
public struct SupervisorContext: Codable, Sendable, Hashable {
    public enum Area: String, Codable, Sendable, Hashable, CaseIterable {
        case inbox, sessions, decided, dashboard, project
        /// The Supervisor page: its goals board. A host from before it reads it as `unknown`
        /// and attaches no context.
        case supervisor
        /// The panel's "Doctor" switch: the question is about the agents' setup, and the host
        /// answers it as a doctor run. A host from before it reads it as `unknown` and answers
        /// as a normal chat.
        case doctor
        /// An area from a newer peer: the host attaches no context for it.
        case unknown

        public init(from decoder: any Decoder) throws {
            self = Area(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }

        public var label: String {
            switch self {
            case .inbox: "Inbox"
            case .sessions: "Sessions"
            case .decided: "Decided for you"
            case .dashboard: "Dashboard"
            case .project: "Project"
            case .supervisor: "Supervisor"
            case .doctor: "Doctor"
            case .unknown: "Elsewhere"
            }
        }
    }

    /// The most one doctor question may cost, in US dollars: the host's cap of a doctor run
    /// (`SupervisorRunKind.doctor`), which the panel's Doctor note shows.
    public static let doctorRunCapUSD = 1.50

    /// The whole context, every field together, in UTF-8 bytes.
    public static let maxBytes = 16 << 10
    public static let maxItemBytes = 240
    public static let maxPathBytes = 1_024
    public static let maxIdBytes = 128

    public let area: Area
    /// An absolute path, when the context is about one project.
    public let projectPath: String?
    public let sessionId: String?
    /// The decision on screen, so the host can re-check whether its command may be shared.
    public let decisionId: UUID?
    /// The item, one line ("Bash · npm test"), shown on the panel's chip.
    public let item: String?
    /// What is on screen, multi-line.
    public let excerpt: String

    /// Sanitizes and bounds every field; a path that is not absolute and an id with hidden
    /// or whitespace characters are dropped.
    public init(
        area: Area, projectPath: String? = nil, sessionId: String? = nil, decisionId: UUID? = nil, item: String? = nil,
        excerpt: String
    ) {
        self.area = area
        self.projectPath = projectPath.flatMap(Self.path)
        self.sessionId = sessionId.flatMap(Self.identifier)
        self.decisionId = decisionId
        let line = item.map { Self.fit(TextSanitizer.plain($0, maxLength: Self.maxItemBytes), bytes: Self.maxItemBytes) }
        self.item = line?.isEmpty == false ? line : nil
        let used = (self.projectPath?.utf8.count ?? 0) + (self.sessionId?.utf8.count ?? 0) + (self.item?.utf8.count ?? 0)
        self.excerpt = TextSanitizer.multiline(excerpt, maxBytes: Self.maxBytes - used)
    }

    private enum CodingKeys: String, CodingKey {
        case area, projectPath, sessionId, decisionId, item, excerpt
    }

    /// Missing fields default, and whatever arrives is bounded again.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            area: try container.decodeIfPresent(Area.self, forKey: .area) ?? .unknown,
            projectPath: try container.decodeIfPresent(String.self, forKey: .projectPath),
            sessionId: try container.decodeIfPresent(String.self, forKey: .sessionId),
            decisionId: try container.decodeIfPresent(UUID.self, forKey: .decisionId),
            item: try container.decodeIfPresent(String.self, forKey: .item),
            excerpt: try container.decodeIfPresent(String.self, forKey: .excerpt) ?? "")
    }

    /// "Inbox · Bash · npm test": what the chip and the thread show.
    public var label: String {
        item.map { area.label + " · " + $0 } ?? area.label
    }

    /// Bytes of every field together.
    public var byteCount: Int {
        (projectPath?.utf8.count ?? 0) + (sessionId?.utf8.count ?? 0) + (item?.utf8.count ?? 0) + excerpt.utf8.count
    }

    static func path(_ value: String) -> String? {
        guard value.hasPrefix("/"), value.utf8.count <= maxPathBytes,
              TextSanitizer.plain(value, maxLength: maxPathBytes) == value
        else { return nil }
        return value
    }

    static func identifier(_ value: String) -> String? {
        guard !value.isEmpty, value.utf8.count <= maxIdBytes, !value.contains(" "),
              TextSanitizer.plain(value, maxLength: maxIdBytes) == value
        else { return nil }
        return value
    }

    /// `text` cut on a Character boundary to `bytes` UTF-8 bytes.
    static func fit(_ text: String, bytes: Int) -> String {
        var output = ""
        var used = 0
        for character in text {
            used += character.utf8.count
            guard used <= bytes else { break }
            output.append(character)
        }
        return output
    }
}

// MARK: - Secrets

extension SupervisorContext {
    /// `DecisionRecord.ruleReason` of a request the rules engine escalated because it reads a
    /// secret (the engine's `ReadScope.sensitiveReason`).
    public static let sensitiveRuleReason = "read of sensitive path"

    /// Words that mark a command as touching credentials even when the rules did not say so.
    static let secretMarkers = [
        ".ssh", ".aws", ".gnupg", "keychain", ".env", "id_rsa", "id_ed25519", "id_ecdsa", ".netrc", ".npmrc",
        ".pypirc", "credential", "secret", "password", "passwd", "token", "api_key", "apikey", "api-key",
        "private_key", "private-key", ".pem", ".p12", "bearer", "authorization", "sk-ant", "ghp_", "xox",
        "sk_live_", "sk_test_", "github_pat_", "application support/missioncontrol", "application support/octopod",
    ]

    /// Shapes of a credential written out (case-insensitive): a URL with a user and password,
    /// an AWS access key id, and an assignment to a name ending in KEY, TOKEN, SECRET,
    /// PASSWORD or PASSWD.
    static let secretPatterns: [NSRegularExpression] = [
        #"[a-z][a-z0-9+.-]*://[^\s/@:]+:[^\s/@]*@"#,
        #"akia[0-9a-z]{16}"#,
        #"(key|token|secret|password|passwd)["']?\s*="#,
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    /// Whether the decision's command must never leave the machine for the supervisor: the
    /// rules flagged it as a read of a sensitive path, or its text, with control and hidden
    /// characters removed, names a credential. Such a decision is described by its tool and
    /// its project only (`shownHeadline`).
    public static func isSecretRelated(_ record: DecisionRecord) -> Bool {
        record.ruleReason == sensitiveRuleReason
            || isSecretRelated(text: record.toolName + "\n" + record.headline + "\n" + record.detail)
    }

    /// Whether `raw`, with control and hidden characters removed, names a credential: the
    /// same words and shapes as a decision's text.
    public static func isSecretRelated(text raw: String) -> Bool {
        let text = visible(raw)
        let lowered = text.lowercased()
        if secretMarkers.contains(where: { lowered.contains($0) }) { return true }
        let range = NSRange(text.startIndex..., in: text)
        return secretPatterns.contains { $0.firstMatch(in: text, range: range) != nil }
    }

    /// `text` without control or format scalars (zero-width, bidi), newlines kept.
    static func visible(_ text: String) -> String {
        var output = String.UnicodeScalarView()
        for scalar in text.unicodeScalars where scalar == "\n" || !hiddenCategories.contains(scalar.properties.generalCategory) {
            output.append(scalar)
        }
        return String(output)
    }

    private static let hiddenCategories: Set<Unicode.GeneralCategory> = [.control, .format]

    /// The headline the supervisor may see. The host's headline carries the tool's input
    /// ("<project> · Bash: <command>"), so a decision that touches secrets gets
    /// "<project> · <tool>" instead (the tool alone when its session is not listed), like the
    /// phone push.
    public static func shownHeadline(_ record: DecisionRecord, sessions: [SessionInfo]) -> String {
        guard isSecretRelated(record) else { return record.headline }
        let project = sessions.first { $0.id == record.sessionId }.map { URL(fileURLWithPath: $0.projectPath).lastPathComponent }
        return (project.map { $0 + " · " } ?? "") + record.toolName
    }
}

// MARK: - The global thread

extension ThreadMessage {
    /// `projectPath` of the supervisor thread that belongs to no project (the panel's). Never
    /// a project path: those are absolute.
    public static let globalThread = "mc:global"

    public var isGlobal: Bool {
        projectPath == Self.globalThread
    }
}

extension DecisionRecord {
    /// The rule reason of a request the rules merely do not cover (`HostEngine.undecidedReason`).
    public static let undecidedRuleReason = "not covered by rules"

    /// Whether the supervisor may suggest approving this request (spec §8.5): pending, merely
    /// not covered by the rules (not one they always send to the user, nor one with no reason),
    /// not touching secrets, its detail shown whole, and a plain tool call (no question, plan
    /// or form). The host's tool refuses any other "allow"; the client checks again on its own
    /// record before it shows one.
    public var mayGetAllowSuggestion: Bool {
        status == .pending && ruleReason == Self.undecidedRuleReason && !SupervisorContext.isSecretRelated(self) && !detailTruncated
            && question == nil && plan == nil && form == nil
    }
}
