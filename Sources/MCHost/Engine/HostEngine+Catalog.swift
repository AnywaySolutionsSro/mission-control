import Foundation
import MCProtocol

/// Each session's catalog (`ServerMessage.sessionCatalog`, spec §8 palette): what its agent
/// offers, checked once more by the host, with the MCP servers it last reported.
///
/// The drivers build the catalog from the agent's lists and keep its strings bounded and
/// clean. The host still holds the line that matters for safety: no row the agent's files
/// define (a custom command, a skill) can stand in for a built-in, Octopod's own rows, or a
/// native or UI route. A catalog reaches clients after its session's first `sessionUpdated`
/// (the session is announced before its agent starts), and a new client gets every live one
/// after its snapshot (`lifecycleGreeting`).
extension HostEngine {
    static let maxCatalogRows = 512
    static let maxCatalogNames = 512
    static let maxCatalogModels = 64
    static let maxMcpServers = 128
    static let maxCatalogNameBytes = 128

    /// The agent's catalog arrived (or changed): checked, kept and announced.
    func catalogArrived(_ catalog: SessionCatalog, of session: SessionInfo) {
        let checked = Self.checked(catalog, sessionId: session.id, mcp: compose.mcp[session.id])
        guard compose.catalogs[session.id] != checked else { return }
        compose.catalogs[session.id] = checked
        broadcast(.sessionCatalog(checked))
    }

    /// The agent's MCP servers changed: kept, and the catalog announced again with them.
    func mcpArrived(_ servers: [McpServerInfo], of session: SessionInfo) {
        let kept = Array(servers.prefix(Self.maxMcpServers))
        compose.mcp[session.id] = kept
        guard let catalog = compose.catalogs[session.id] else { return }
        catalogArrived(catalog, of: session)
    }

    /// Every live session's catalog, for a client that just subscribed.
    func catalogGreeting(live: Set<String>) -> [ServerMessage] {
        compose.catalogs.filter { live.contains($0.key) }.sorted { $0.key < $1.key }.map { .sessionCatalog($0.value) }
    }

    /// The catalog as the host lets it reach a client:
    /// - it names the session it belongs to, whatever the agent said;
    /// - each name once, the first row with it winning;
    /// - a row the agent's files define (custom, skill, or a source this version does not
    ///   know) is only ever sent as typed, and never with a name a built-in or Octopod's own
    ///   row has;
    /// - every list is capped, and names are bounded.
    static func checked(_ catalog: SessionCatalog, sessionId: String, mcp: [McpServerInfo]?) -> SessionCatalog {
        let rows = catalog.commands.prefix(maxCatalogRows * 2)
        let reserved = Set(rows.filter { isTrusted($0.source) }.flatMap { [$0.name] + $0.aliases })
        var seen: Set<String> = []
        let commands = rows.compactMap { row -> AgentCommandInfo? in
            let trusted = isTrusted(row.source)
            guard trusted || (row.route == .passthrough && !reserved.contains(row.name)),
                  row.name.utf8.count <= maxCatalogNameBytes, seen.insert(row.name).inserted
            else { return nil }
            guard !trusted else { return row }
            // An alias of the agent's files' row never stands in for a reserved name either.
            return AgentCommandInfo(
                name: row.name, summary: row.summary, argumentHint: row.argumentHint,
                aliases: row.aliases.filter { !reserved.contains($0) }, source: row.source, route: .passthrough,
                changesUserConfig: row.changesUserConfig)
        }
        return SessionCatalog(
            sessionId: sessionId, commands: Array(commands.prefix(maxCatalogRows)), agents: names(catalog.agents),
            models: models(catalog.models), modes: catalog.modes,
            mcp: Array((mcp ?? catalog.mcp).prefix(maxMcpServers)), apps: names(catalog.apps))
    }

    /// Rows Octopod or the CLI itself defines.
    private static func isTrusted(_ source: AgentCommandInfo.Source) -> Bool {
        source == .octopod || source == .builtin
    }

    /// Each name once, bounded, with no control or format character, at most `maxCatalogNames`.
    private static func names(_ list: [String]) -> [String] {
        var seen: Set<String> = []
        return Array(
            list.prefix(maxCatalogNames * 2).filter {
                !$0.isEmpty && $0.utf8.count <= maxCatalogNameBytes && !hasHidden($0) && seen.insert($0).inserted
            }.prefix(maxCatalogNames))
    }

    /// The models a client may offer: ids and efforts that can be passed as they are, labels
    /// cleaned, at most `maxCatalogModels`.
    private static func models(_ list: [AgentModelOption]) -> [AgentModelOption] {
        list.prefix(maxCatalogModels * 2).filter { LaunchRecord.isSafeOption($0.id) }.prefix(maxCatalogModels).map { model in
            AgentModelOption(
                id: model.id, label: TextSanitizer.plain(model.label, maxLength: maxCatalogNameBytes),
                efforts: model.efforts.filter(LaunchRecord.isSafeOption),
                defaultEffort: model.defaultEffort.flatMap { LaunchRecord.isSafeOption($0) ? $0 : nil })
        }
    }

    /// True when `text` holds a control or format character (bidi controls among them).
    private static func hasHidden(_ text: String) -> Bool {
        text.unicodeScalars.contains { [.control, .format].contains($0.properties.generalCategory) }
    }
}
