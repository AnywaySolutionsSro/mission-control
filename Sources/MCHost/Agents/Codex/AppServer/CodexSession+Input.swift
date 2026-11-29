import Foundation
import MCProtocol

/// A user message as Codex's input parts, and the thread's queue of messages for the next turn.
///
/// app-server reads no slash command in a message, so the two a palette row sends as text
/// are turned into what the TUI would send:
/// - a message that is exactly `/init` becomes Codex's own init prompt;
/// - a message that begins with `/<skill>` names that skill as `$<skill>` and carries it
///   as a `skill` part, when Codex listed the skill.
///
/// Nothing else of a message is read as a command, and a skill's file is only ever the
/// path Codex gave for it, never one the client sent.
extension CodexSession {
    static let maxInputBytes = 1 << 20
    static let maxMentions = 64
    /// Queued messages the session keeps track of; one more is refused.
    static let maxQueued = 256
    static let initCommand = "/init"
    static let commandPrefix: Character = "/"
    static let skillPrefix = "$"

    /// The message's text, then its mentions: images and files as paths under the working
    /// directory, skills Codex listed as `skill` parts. An agent, an app or a skill Codex
    /// did not list rides in the text as the user typed it, and that is said once.
    func parts(of input: AgentInput) throws(AgentFailure) -> [CodexInput] {
        guard input.text.utf8.count <= Self.maxInputBytes, input.mentions.count <= Self.maxMentions else {
            throw .refused("message size")
        }
        let typed = Self.typedSkill(input.text).flatMap { skills[$0] }
        var named: Set<String> = []
        var parts = Self.text(input.text, skill: typed).map { [CodexInput.text($0)] } ?? []
        if let typed, named.insert(typed.name).inserted, let path = typed.path { parts.append(.skill(name: typed.name, path: path)) }
        var asText = false
        for mention in input.mentions {
            switch mention.kind {
            case .image: parts.append(.localImage(path: try confined(mention.path)))
            case .file: parts.append(.mention(name: try Self.mentionName(mention.name), path: try confined(mention.path)))
            case .skill:
                guard let skill = skills[mention.name], let path = skill.path else {
                    asText = true
                    continue
                }
                if named.insert(skill.name).inserted { parts.append(.skill(name: skill.name, path: path)) }
            case .agent, .app, .unknown: asText = true
            }
        }
        guard !parts.isEmpty else { throw .refused("empty message") }
        if asText, !warnedAboutMentions {
            warnedAboutMentions = true
            publish([.notice(.warning(Self.mentionsAsTextWarning))])
        }
        return parts
    }

    /// The text to send: the init prompt for `/init`, `$name …` for a typed skill, else the
    /// text as it is. Nil when there is none.
    static func text(_ typed: String, skill: CodexCatalog.Skill?) -> String? {
        if typed.trimmingCharacters(in: .whitespacesAndNewlines) == initCommand { return CodexParity.initPrompt }
        guard skill != nil, let slash = typed.firstIndex(of: commandPrefix) else { return typed.isEmpty ? nil : typed }
        return skillPrefix + typed[typed.index(after: slash)...]
    }

    /// The name after a leading `/`, when the message begins with one: `/review the diff`
    /// is `review`. Only as much of the text as a name can be long is read.
    static func typedSkill(_ text: String) -> String? {
        let start = text.drop(while: \.isWhitespace)
        guard start.first == commandPrefix else { return nil }
        let word = start.dropFirst().prefix(CodexShown.nameLength + 1).prefix { !$0.isWhitespace }
        return word.isEmpty || word.count > CodexShown.nameLength ? nil : String(word)
    }

    /// `relative` under the working directory. Refused when it could name anything else:
    /// no path, an absolute one, a `.` or `..` part, an empty part, or hidden characters.
    /// The path is not resolved here: the engine checks what a mention points at before it
    /// sends it.
    private func confined(_ relative: String?) throws(AgentFailure) -> String {
        guard let relative, CodexReplies.isRelativePath(relative) else { throw .refused("mention path") }
        return cwd + "/" + relative
    }

    private static func mentionName(_ name: String) throws(AgentFailure) -> String {
        guard CodexShown.isClean(name, maxLength: CodexShown.pathLength) else { throw .refused("mention name") }
        return name
    }

    // MARK: The queue

    /// `thread/queue/add`: Codex holds the message and takes it when the running turn ends.
    /// The entry's id is kept, so the message can be taken back (`cancelInput`).
    func queue(_ parts: [CodexInput], for clientId: UUID) async throws(AgentFailure) {
        let key = clientId.uuidString.lowercased()
        guard queued.count < Self.maxQueued else { throw .refused("too many messages queued") }
        let reply = try await request(.queueAdd(threadId: thread, clientId: key, input: parts))
        if let id = WireField.id(reply["queuedSubmission"], "id"), CodexEventMapper.isItemId(id) { queued[key] = id }
        publish([.inputState(clientId: clientId, .queued)])
    }

    /// Takes back a message that waits in the thread's queue. A message Codex already took
    /// (a steer is part of its turn at once) cannot be taken back.
    public func cancelInput(_ clientId: UUID) async throws(AgentFailure) {
        try requireRunning()
        guard let id = queued[clientId.uuidString.lowercased()] else { throw .unsupported("cancel input") }
        try await unqueue(id)
    }

    /// `thread/queue/delete`. When Codex says the entry is gone, the message it held is
    /// reported as dropped; when it says nothing was deleted, the turn already took it.
    func unqueue(_ id: String) async throws(AgentFailure) {
        let reply = try await request(.queueDelete(threadId: thread, id: id))
        let owner = queued.first { $0.value == id }?.key
        if let owner { queued[owner] = nil }
        guard WireField.bool(reply, "deleted") == true else { throw .refused("not queued") }
        if let client = owner.flatMap(UUID.init(uuidString:)) { publish([.inputState(clientId: client, .dropped)]) }
    }
}
