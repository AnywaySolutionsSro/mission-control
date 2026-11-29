import Foundation
import MCProtocol

/// Builds a session's `SessionCatalog` from what the CLI lists (`initialize`, and later
/// `commands_changed` and `reload_plugins`).
///
/// Every string of the CLI's is untrusted, and a project's files decide some of them (a
/// command's name, its description):
/// - A name is kept only when it is 1 to 128 bytes of `[A-Za-z0-9._:-]` and starts with a
///   letter or a digit. It is what gets sent, so it is never cleaned: an entry whose name
///   does not fit is left out.
/// - Descriptions and hints are sanitized and cut. Lists are capped.
/// - The route of a row comes from `ClaudeParity`, by the exact name, and only for a
///   built-in. Any other entry is passthrough: its text is sent when the user picks it.
/// - An entry that is not a built-in and is called like a built-in, like one of its aliases
///   or like a row of Octopod's own is left out, so no file can stand in for those.
///
/// The catalog is data for the palette. Nothing here runs a command.
enum ClaudeCatalog {
    static let maxEntries = 512
    static let maxAliases = 8
    static let maxEfforts = 16
    static let maxNameBytes = 128
    static let maxSummaryLength = 200
    static let maxHintLength = 120
    /// A plugin's command or skill is called `<plugin>:<name>`.
    static let namespaceSeparator: Character = ":"

    /// What the CLI last listed. The session keeps it, to build the catalog again when a
    /// part changes.
    struct Listing: Sendable, Equatable {
        var commands: [ClaudeCommandEntry]
        var agents: [ClaudeAgentEntry]
        var models: [ClaudeModelEntry]

        init(_ reply: ClaudeInitializeReply) {
            commands = reply.commands
            agents = reply.agents
            models = reply.models
        }
    }

    /// The catalog of a session launched in `launched`: bypass is offered only to a session
    /// that was launched in it.
    static func make(
        sessionId: String, reply: ClaudeInitializeReply, mcp: [McpServerInfo], launched: PermissionMode = .rules
    ) -> SessionCatalog {
        make(sessionId: sessionId, listing: Listing(reply), mcp: mcp, launched: launched)
    }

    static func make(sessionId: String, listing: Listing, mcp: [McpServerInfo], launched: PermissionMode) -> SessionCatalog {
        var agentNames: Set<String> = []
        let agents = listing.agents.prefix(maxEntries).map(\.name).filter { isName($0) && agentNames.insert($0).inserted }
        return SessionCatalog(
            sessionId: sessionId, commands: commands(listing.commands), agents: agents, models: models(listing.models),
            modes: PermissionMode.allCases.filter { $0 != .bypass || launched == .bypass }, mcp: mcp)
    }

    /// What picking `entry` does: `ClaudeParity`'s word for a built-in, passthrough for any other.
    static func route(for entry: ClaudeCommandEntry) -> AgentCommandInfo.Route {
        entry.builtin ? ClaudeParity.route(builtin: entry.name) : .passthrough
    }

    /// The CLI's rows in its order, then Octopod's own rows the CLI did not list.
    static func commands(_ entries: [ClaudeCommandEntry]) -> [AgentCommandInfo] {
        let listed = entries.prefix(maxEntries)
        var reserved = Set(ClaudeParity.ownRows.map(\.name))
        for entry in listed where entry.builtin {
            reserved.insert(entry.name)
            reserved.formUnion(entry.aliases.prefix(maxAliases))
        }
        var names: Set<String> = []
        var rows = listed.compactMap { entry -> AgentCommandInfo? in
            guard isName(entry.name), !(entry.builtin && ClaudeParity.hidden.contains(entry.name)),
                  entry.builtin || !reserved.contains(entry.name), names.insert(entry.name).inserted
            else { return nil }
            return row(entry, reserved: reserved)
        }
        rows += ClaudeParity.ownRows.filter { names.insert($0.name).inserted }.map { own in
            AgentCommandInfo(
                name: own.name, summary: own.summary, argumentHint: nil, aliases: [], source: .octopod,
                route: ClaudeParity.route(builtin: own.name), changesUserConfig: false)
        }
        return rows
    }

    private static func row(_ entry: ClaudeCommandEntry, reserved: Set<String>) -> AgentCommandInfo {
        let hint = plain(entry.argumentHint, maxLength: maxHintLength)
        let aliases = entry.aliases.prefix(maxAliases).filter { isName($0) && (entry.builtin || !reserved.contains($0)) }
        let source: AgentCommandInfo.Source = if entry.builtin {
            .builtin
        } else {
            entry.name.contains(namespaceSeparator) ? .skill : .custom
        }
        return AgentCommandInfo(
            name: entry.name, summary: plain(entry.description, maxLength: maxSummaryLength),
            argumentHint: hint.isEmpty ? nil : hint, aliases: aliases, source: source, route: route(for: entry),
            changesUserConfig: entry.builtin && ClaudeParity.changesUserConfig.contains(entry.name))
    }

    private static func models(_ entries: [ClaudeModelEntry]) -> [AgentModelOption] {
        var ids: Set<String> = []
        return entries.prefix(maxEntries).compactMap { entry -> AgentModelOption? in
            guard LaunchRecord.isSafeOption(entry.value), ids.insert(entry.value).inserted else { return nil }
            let label = plain(entry.displayName ?? "", maxLength: maxNameBytes)
            return AgentModelOption(
                id: entry.value, label: label.isEmpty ? entry.value : label,
                efforts: entry.effortLevels.prefix(maxEfforts).filter(LaunchRecord.isSafeOption), defaultEffort: nil)
        }
    }

    /// A command's or an agent's name that can be shown and sent exactly as it is.
    static func isName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, first.isASCII else { return false }
        let startsWell = first.properties.isAlphabetic || first.properties.numericType != nil
        return startsWell && ClaudeWireRead.identifier(.string(name), maxBytes: maxNameBytes) != nil
    }

    static func plain(_ text: String, maxLength: Int) -> String {
        TextSanitizer.plain(String(text.prefix(4 * maxLength)), maxLength: maxLength)
    }
}
