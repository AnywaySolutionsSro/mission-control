import Foundation
import MCProtocol

/// A user message as Codex's input parts, and the thread's queue of messages for the next turn.
///
/// app-server reads no slash command in a message. So:
/// - a message that is exactly `/init` becomes Codex's own init prompt;
/// - a message that begins with `/<skill>` names that skill as `$<skill>` and carries it
///   as a `skill` part, when Codex listed the skill;
/// - a message that begins with `/` and any other built-in's name (`CodexParity.names`) is
///   refused before anything is written: as text it would only reach the model, and the
///   palette is the way to the command.
///
/// Nothing else of a message is read as a command, and a skill's file is only ever the
/// path Codex gave for it, never one the client sent.
extension CodexSession {
    static let maxInputBytes = 1 << 20
    static let maxMentions = 64
    /// Queued messages the session keeps track of; one more is refused.
    static let maxQueued = 256
    static let initName = "init"
    static let initCommand = "/init"
    static let commandPrefix: Character = "/"
    static let skillPrefix = "$"

    /// A message Codex holds for the next turn.
    struct QueuedEntry: Sendable, Equatable {
        /// Codex's id for the entry.
        let id: String
        /// The client's id of the message.
        let client: UUID
        /// Turn ends the entry may still see before the session forgets it: Codex takes one
        /// message when a turn ends, so an entry behind `n` others is taken after `n + 1`.
        let turnsLeft: Int
    }

    /// What can be refused without reading a file or waiting: the sizes, a typed built-in,
    /// and the shape of every mention's path and name.
    func admit(_ input: AgentInput) throws(AgentFailure) {
        guard input.text.utf8.count <= Self.maxInputBytes, input.mentions.count <= Self.maxMentions else {
            throw .refused("message size")
        }
        if let name = Self.typedName(input.text), CodexParity.names.contains(name), !Self.isInit(input.text) {
            throw .refused(CodexParity.paletteOnly(name))
        }
        for mention in input.mentions where mention.kind == .image || mention.kind == .file {
            let path = mention.path ?? ""
            // An image may be one of the session's uploads, named by its absolute path.
            let upload = mention.kind == .image && spec.uploadFolder.map { ClaudeAttachments.uploadName(path, in: $0.path) != nil } == true
            guard mention.path != nil, upload || CodexReplies.isRelativePath(path) else {
                throw .refused(CodexAttachments.Refusal.path.rawValue)
            }
            guard mention.kind == .image || CodexShown.isClean(mention.name, maxLength: CodexShown.pathLength) else {
                throw .refused("mention name")
            }
        }
    }

    /// The message's text, then its mentions: images and files as checked paths under the
    /// working directory, skills Codex listed as `skill` parts. An agent, an app or a skill
    /// Codex did not list rides in the text as the user typed it, and that is said once.
    func parts(of input: AgentInput) async throws(AgentFailure) -> [CodexInput] {
        var paths = ArraySlice(try await checkedPaths(input.mentions))
        let typed = Self.typedName(input.text).flatMap { skills[$0] }
        var named: Set<String> = []
        var parts = Self.text(input.text, skill: typed).map { [CodexInput.text($0)] } ?? []
        if let typed, named.insert(typed.name).inserted, let path = typed.path { parts.append(.skill(name: typed.name, path: path)) }
        var asText = false
        for mention in input.mentions {
            switch mention.kind {
            case .image: parts.append(.localImage(path: paths.removeFirst()))
            case .file: parts.append(.mention(name: mention.name, path: paths.removeFirst()))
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

    /// One path per image and file mention, in order, each checked on disk
    /// (`CodexAttachments`). The check runs off the session's executor and is given
    /// `writeTimeout` of real time; one that takes longer refuses the message.
    private func checkedPaths(_ mentions: [Mention]) async throws(AgentFailure) -> [String] {
        let wanted = mentions.filter { $0.kind == .image || $0.kind == .file }
        guard !wanted.isEmpty else { return [] }
        let uploads = spec.uploadFolder?.path
        let outcome = await BoundedWork.run(within: writeTimeout) { [files, cwd] in files.mentions(wanted, cwd, uploads) }
        guard case .finished(let checked) = outcome else { throw .refused(CodexAttachments.Refusal.unreadable.rawValue) }
        switch checked {
        case .success(let paths) where paths.count == wanted.count: return paths
        case .success: throw .refused(CodexAttachments.Refusal.unreadable.rawValue)
        case .failure(let refusal): throw .refused(refusal.rawValue)
        }
    }

    /// The text to send: the init prompt for `/init`, `$name …` for a typed skill, else the
    /// text as it is. Nil when there is none.
    static func text(_ typed: String, skill: CodexCatalog.Skill?) -> String? {
        if isInit(typed) { return CodexParity.initPrompt }
        guard skill != nil, let slash = typed.firstIndex(of: commandPrefix) else { return typed.isEmpty ? nil : typed }
        return skillPrefix + typed[typed.index(after: slash)...]
    }

    /// True when the whole message is `/init`, spaces aside.
    static func isInit(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines) == initCommand
    }

    /// The name after a leading `/`, when the message begins with one: `/review the diff`
    /// is `review`. Only as much of the text as a name can be long is read.
    static func typedName(_ text: String) -> String? {
        let start = text.drop(while: \.isWhitespace)
        guard start.first == commandPrefix else { return nil }
        let word = start.dropFirst().prefix(CodexCatalog.maxNameBytes + 1).prefix { !$0.isWhitespace }
        return word.isEmpty || word.count > CodexCatalog.maxNameBytes ? nil : String(word)
    }

    // MARK: The queue

    /// `thread/queue/add`: Codex holds the message and takes it when the running turn ends.
    /// The entry carries no policy, so it is refused while the mode's policy is not the one
    /// Codex last got: the turn it starts would run with the old one. A mode change after
    /// it was added takes it back (`takeBackQueue`).
    ///
    /// The line goes out under the message's own id, so a message that is queued again is
    /// queued once. `id` is the JSON-RPC id of a line that is written again (`Resend.retry`).
    func queue(_ parts: [CodexInput], for clientId: UUID, id: Int64? = nil) async throws(AgentFailure) {
        let key = clientId.uuidString.lowercased()
        guard appliedPolicy == currentPolicy else { throw .refused(Self.modeChangedMidTurn) }
        guard queued.count + queueing.count < Self.maxQueued else { throw .refused("too many messages queued") }
        queueing.insert(key)
        defer { queueing.remove(key) }
        _ = try await request(.queueAdd(threadId: thread, clientId: key, input: parts), writeId: clientId, id: id)
    }

    /// The answer to a `thread/queue/add`, noted when its line is read and not when the
    /// caller wakes up: the lines after it (the turn ending, Codex taking the message) are
    /// read first. The message is reported as queued, and the entry's id is kept so the
    /// message can be taken back (`cancelInput`). An answer that names no message the
    /// session is queueing changes nothing.
    func queueAnswered(_ reply: JSONValue) {
        let entry = reply["queuedSubmission"]
        // One message is queued at a time (`send` is serialised), so an answer that names
        // no message is that one's.
        guard let key = WireField.string(entry, "clientUserMessageId").map({ $0.lowercased() }) ?? queueing.first,
              queueing.contains(key), let client = UUID(uuidString: key)
        else { return count("queue-answer-unmatched") }
        if let id = WireField.id(entry, "id"), CodexEventMapper.isItemId(id) {
            queued[key] = QueuedEntry(id: id, client: client, turnsLeft: queued.count + 2)
        }
        publish([.inputState(clientId: client, .queued)])
        // The mode changed while the add was on its way: the entry is taken back. A fold
        // writes nothing: after it, `holdToPolicy` takes back what must not run.
        if appliedPolicy != currentPolicy, !restoring.folding { Task { await self.takeBackQueue() } }
    }

    /// Takes back a message that waits in the thread's queue. A message Codex already took
    /// (a steer is part of its turn at once) cannot be taken back.
    public func cancelInput(_ clientId: UUID) async throws(AgentFailure) {
        try requireRunning()
        guard let entry = queued[clientId.uuidString.lowercased()] else { throw .unsupported("cancel input") }
        try await unqueue(entry.id)
    }

    /// `thread/queue/delete`. When Codex says the entry is gone, the message it held is
    /// reported as dropped; when it says nothing was deleted, the turn already took it.
    func unqueue(_ id: String) async throws(AgentFailure) {
        let reply = try await request(.queueDelete(threadId: thread, id: id))
        let owner = queued.first { $0.value.id == id }?.key
        if let owner { queued[owner] = nil }
        guard WireField.bool(reply, "deleted") == true else { throw .refused("not queued") }
        if let client = owner.flatMap(UUID.init(uuidString:)) { publish([.inputState(clientId: client, .dropped)]) }
    }
}
