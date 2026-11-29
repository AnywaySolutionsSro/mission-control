import Foundation
import MCProtocol

/// What a Codex session offers: the built-in rows of `CodexParity`, the user's skills, the
/// models, the modes and the MCP servers.
///
/// The three lists are app-server's answers (`model/list`, `collaborationMode/list`,
/// `skills/list`), so every string in them is untrusted. Each is cleaned and bounded, and an
/// entry that would have to be changed to be shown or sent is left out. A list of the wrong
/// kind (`.null` for a read that failed) is an empty one.
///
/// Nothing here runs anything. A row is only what the palette shows: a command runs when
/// the user picks or types it, and then by its name in Octopod's own tables.
enum CodexCatalog {
    static let maxSkillFolders = 16
    static let maxEfforts = 16
    static let maxSkills = WireField.maxListCount
    static let maxNameBytes = 128
    private static let namePunctuation: Set = [UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: ":"), UInt8(ascii: "-")]

    /// One enabled skill of `skills/list`.
    struct Skill: Sendable, Equatable {
        /// Shown and sent exactly as it came.
        let name: String
        let summary: String
        /// The skill's file as Codex named it, for `UserInput.skill`. Nil when it is not a
        /// clean absolute path: the skill is then named in the message's text only.
        let path: String?
    }

    /// - Models: visible ones with a plain id, each once.
    /// - Modes: the writable modes and bypass only in a trusted folder; plan only when Codex
    ///   lists it.
    /// - Commands: `CodexParity.commands`, then the enabled skills.
    /// - MCP servers: as given, each once, without those whose name is not shown as it came.
    static func make(
        sessionId: String, models: JSONValue, modes: JSONValue, skills: JSONValue, mcp: [McpServerInfo], folderTrusted: Bool
    ) -> SessionCatalog {
        SessionCatalog(
            sessionId: sessionId, commands: commands(skills: self.skills(skills) ?? []), agents: [], models: self.models(models),
            modes: self.modes(modes, folderTrusted: folderTrusted), mcp: servers(mcp))
    }

    /// The same catalog with other skills: what changes when Codex reports `skills/changed`.
    static func replacing(skills: [Skill], in catalog: SessionCatalog) -> SessionCatalog {
        SessionCatalog(
            sessionId: catalog.sessionId, commands: commands(skills: skills), agents: catalog.agents, models: catalog.models,
            modes: catalog.modes, mcp: catalog.mcp)
    }

    /// The built-in rows, then one row per skill: sent as the user types it.
    static func commands(skills: [Skill]) -> [AgentCommandInfo] {
        CodexParity.commands + skills.map { skill in
            AgentCommandInfo(
                name: skill.name, summary: skill.summary, argumentHint: nil, aliases: [], source: .skill, route: .passthrough,
                changesUserConfig: false)
        }
    }

    static func models(_ listed: JSONValue) -> [AgentModelOption] {
        var ids: Set<String> = []
        return (WireField.array(listed, "data") ?? []).compactMap { entry -> AgentModelOption? in
            guard WireField.bool(entry, "hidden") != true, let id = option(entry, "id"), ids.insert(id).inserted else { return nil }
            let label = CodexShown.line(WireField.string(entry, "displayName") ?? "", maxLength: CodexShown.nameLength)
            let efforts = (WireField.array(entry, "supportedReasoningEfforts") ?? []).prefix(maxEfforts)
                .compactMap { option($0, "reasoningEffort") }
            return AgentModelOption(
                id: id, label: label.isEmpty ? id : label, efforts: efforts, defaultEffort: option(entry, "defaultReasoningEffort"))
        }
    }

    static func modes(_ listed: JSONValue, folderTrusted: Bool) -> [PermissionMode] {
        let offersPlan = (WireField.array(listed, "data") ?? []).contains { WireField.string($0, "mode") == CodexCollaboration.plan.mode }
        return (folderTrusted ? [.rules, .acceptEdits] : [.rules]) + (offersPlan ? [.plan] : []) + (folderTrusted ? [.bypass] : [])
    }

    /// The enabled skills, each name once, at most `maxSkills`. Nil when the answer holds
    /// no list. Left out: a skill switched off, and a name that is not a plain identifier
    /// (`isSkillName`) or is the name of one of Codex's built-ins.
    static func skills(_ listed: JSONValue) -> [Skill]? {
        guard let folders = WireField.array(listed, "data") else { return nil }
        var names: Set<String> = []
        let entries = folders.prefix(maxSkillFolders).flatMap { WireField.array($0, "skills") ?? [] }
        return entries.prefix(maxSkills).compactMap { skill -> Skill? in
            guard WireField.bool(skill, "enabled") != false, let name = WireField.string(skill, "name"), isSkillName(name),
                  names.insert(name).inserted
            else { return nil }
            let summary = WireField.string(skill, "shortDescription") ?? WireField.string(skill, "description") ?? ""
            let path = WireField.string(skill, "path").flatMap { isAbsolutePath($0) ? $0 : nil }
            return Skill(name: name, summary: CodexShown.line(summary), path: path)
        }
    }

    /// Each server once. A server whose name would have to be changed to be shown (a hidden
    /// character, too long, empty) is left out: a cleaned name could be another server's.
    static func servers(_ listed: [McpServerInfo]) -> [McpServerInfo] {
        var names: Set<String> = []
        return listed.prefix(CodexEventMapper.maxServers).compactMap { server -> McpServerInfo? in
            guard CodexEventMapper.isServerName(server.name), names.insert(server.name).inserted else { return nil }
            return McpServerInfo(name: server.name, state: server.state, toolCount: server.toolCount.map { max(0, $0) })
        }
    }

    /// A name shown and sent exactly as it came: 1 to `maxNameBytes` bytes of
    /// `[A-Za-z0-9._:-]`, starting with a letter or a digit, and not a built-in's name.
    static func isSkillName(_ name: String) -> Bool {
        guard (1...maxNameBytes).contains(name.utf8.count), let first = name.utf8.first, isAlphanumeric(first) else { return false }
        return name.utf8.allSatisfy { isAlphanumeric($0) || namePunctuation.contains($0) } && !CodexParity.names.contains(name)
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
    }

    /// An absolute path with nothing hidden and no `.` or `..` part.
    static func isAbsolutePath(_ path: String) -> Bool {
        guard path.hasPrefix("/"), CodexShown.isClean(path, maxLength: CodexShown.pathLength) else { return false }
        return !path.split(separator: "/").contains { $0 == "." || $0 == ".." }
    }

    /// A model or effort name that is safe to send back as an option, else `nil`.
    private static func option(_ value: JSONValue, _ key: String) -> String? {
        WireField.string(value, key).flatMap { LaunchRecord.isSafeOption($0) ? $0 : nil }
    }
}
