import Foundation
import MCProtocol

/// What the mention picker lists besides files, built once per catalog: the session's agents
/// (Claude) or skills (Codex), names checked and folded for ranking. A keystroke only ranks.
///
/// Names go back into the composer, so only the palette's safe names are kept
/// (`CommandPalette.isSafeName`: plain ASCII, not first `-` or `.`), once each without case.
public struct MentionIndex: Equatable, Sendable {
    let mentions: [Mention]
    private let names: [String]
    /// Which build this is: two indexes are equal only when they are the same build.
    private let version: UUID

    public static let empty = MentionIndex(mentions: [])

    public init(catalog: SessionCatalog?, agent: AgentKind) {
        self.init(mentions: Self.mentions(in: catalog, agent: agent))
    }

    init(mentions: [Mention]) {
        self.mentions = mentions
        names = mentions.map { mention in
            MentionPicker.probe?.record()
            return mention.name.lowercased()
        }
        version = UUID()
    }

    public static func == (lhs: MentionIndex, rhs: MentionIndex) -> Bool {
        lhs.version == rhs.version
    }

    /// Agents for Claude; skills, then apps for Codex; from the first `SessionCatalogStore.Limits` entries.
    static func mentions(in catalog: SessionCatalog?, agent: AgentKind) -> [Mention] {
        guard let catalog else { return [] }
        var seen: Set<String> = []
        let kept: (String) -> Bool = { CommandPalette.isSafeName($0) && seen.insert($0.lowercased()).inserted }
        switch agent {
        case .claude:
            return catalog.agents.prefix(SessionCatalogStore.Limits.agents).filter(kept).map {
                Mention(kind: .agent, name: $0, path: nil)
            }
        case .codex:
            let skills = catalog.commands.prefix(SessionCatalogStore.Limits.commands)
                .filter { $0.source == .skill && kept($0.name) }
                .map { Mention(kind: .skill, name: $0.name, path: nil) }
            let apps = catalog.apps.prefix(SessionCatalogStore.Limits.agents).filter(kept).map { Mention(kind: .app, name: $0, path: nil) }
            return skills + apps
        case .unknown:
            return []
        }
    }

    /// The mentions matching `query` (already lowercased) best first: exact name, prefix,
    /// contains; ties keep catalog order. At most `limit`.
    func ranked(_ query: String, limit: Int) -> [Mention] {
        guard !query.isEmpty else { return Array(mentions.prefix(max(limit, 0))) }
        var matches: [(rank: Int, index: Int)] = []
        for index in names.indices {
            if let rank = SlashCommands.rank(folded: names[index], summary: "", query: query) {
                matches.append((rank, index))
            }
        }
        matches.sort { ($0.rank, $0.index) < ($1.rank, $1.index) }
        return matches.prefix(max(limit, 0)).map { mentions[$0.index] }
    }
}
