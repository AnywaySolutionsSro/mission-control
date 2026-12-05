import Foundation

/// Optional abilities a host announces in its snapshot (`"features":[…]`), so a newer
/// client uses them only with a host that understands them. An older client ignores the
/// field; an older host omits it.
public enum HostFeature: String, Sendable, CaseIterable {
    /// Answers `ClientMessage.ping` with `ServerMessage.pong`.
    case ping
    /// Drives sessions through the agents' structured protocols: answers the session
    /// commands, modes, catalog, file search and input states of protocol version 3.
    case structuredSessions
    /// Answers every `sendText` that carries a `clientId` with that message's `inputState`
    /// (or an error), acknowledges a repeated `clientId` without sending it again, and
    /// answers every `cancelInput` with `dropped` or `delivered`. A client may then offer
    /// "Send again" safely.
    case confirmsInput

    /// Answers pings ahead of everything else and reads the acknowledgement a ping's nonce
    /// carries (`LinkAck`). Only with such a host does a client send those nonces and use the
    /// fast liveness limits (`Heartbeat.default`): an older host answers a ping in turn,
    /// behind a slow request, and would be declared dead.
    case linkAck
    /// Reads acknowledgements of bytes still arriving and admits lines by time on a slow link
    /// (`ClientFeature.adaptiveAck`). Only with such a host does a client acknowledge in small
    /// steps and every `Pinger.ackPoll`: an older host would answer each with a pong.
    case adaptiveAck
    /// Sends `ServerMessage.failure` (a `HostError` with its subject and code) instead of
    /// `ServerMessage.error` to a client that announced `ClientFeature.structuredErrors`.
    case structuredErrors
    /// Answers `ClientMessage.openSignInTerminal` with `ServerMessage.signInTerminal`: Claude
    /// signs in in a terminal window on the Studio that the client shows.
    case signInTerminal
    /// Runs a supervisor's session control itself when a client sends
    /// `ClientMessage.recordProposalControl`, once per card across clients. A client then sends
    /// only that; with an older host it sends the control's own request.
    case runsProposedControls
    /// Serves the Supervisor as a development assistant: the board (`openBoard` and the goal
    /// and step messages), proposal records acted on by id (`actOnProposal`), and note edits
    /// (`editNote`, `confirmNote`). A client sends none of them to a host without it.
    case supervisorAssistant
    /// Serves the assistant's later requests: the user's order of goals (`orderGoals`), a
    /// brief the user edited before starting it (`reviseBrief`, `StartOrigin.revision`), and
    /// one presence proof for the ticked briefs of a batch (`StartOrigin.batch`,
    /// `PresenceStatement.startBriefs`). A client sends none of them to a host without it.
    case assistantEdits
    /// Serves standing grants (assistant spec §7): `openGrants`, `giveGrant`, `revokeGrants`
    /// and `auditEntries`. A client sends none of them to a host without it.
    case grants
    /// Lists every note to the memory view (`openMemory`, `closeMemory`, `memoryNotes`). A
    /// client sends neither to a host without it, and shows the global notes it has instead.
    case memoryView
    /// Streams the Supervisor's answers to a client that announced `ClientFeature.threadDeltas`
    /// (`threadDelta`, `threadActivity`), and answers `stopSupervisorTurn` and
    /// `newSupervisorConversation`. A client sends neither to a host without it.
    case supervisorStreaming
    /// Answers `ClientMessage.supervisorHelping` with the last seven days' counts
    /// (`HelpingReport`). A client asks only a host with it.
    case supervisorHelping
    /// Marks a message a standing grant sent to a session with its author
    /// (`TimelineItem.author`), so a client draws it as the Supervisor's, not the user's.
    case messageAuthors
    /// Keeps each agent's subscription windows (Claude's and Codex's) and sends them as
    /// `ServerMessage.agentUsage` to a client that announced `ClientFeature.agentUsage`; reads
    /// Codex's itself while none of its sessions runs. With an older host a client shows
    /// Claude's from `HostEvent.usage` and Codex's from the health sample.
    case agentUsage
    /// Lists, adds, edits and removes MCP servers through the agents' own CLIs
    /// (`listMcpServers`, `previewMcpChange`, `confirmMcpChange`), and signs a Claude session
    /// in to a server (`SessionCommand.mcpLogin`). A client sends none of them to a host
    /// without it.
    case mcpServers
    /// Reads whether Codex trusts a listed project (`readFolderTrust`) and asks Codex to
    /// record that it does (`trustFolder`), answering both with `folderTrust`. A client sends
    /// neither to a host without it, and checks no trust in New session.
    case folderTrust
    /// Answers every `startSession` and `resumeConversation` with `sessionStarted` once the
    /// agent runs, or with a `failure` that carries its `reason`. Only with such a host does
    /// New session stay open until the start is answered; with an older one it closes at once.
    case startOutcomes
    /// Keeps the MCP servers the owner turned off in Octopod, per agent, in its own config
    /// (`setMcpServersOff`, from a laptop with a proof of `PresenceStatement.mcpUse`), sends
    /// them as `mcpServersOff` after the snapshot and on every change, and turns them off in
    /// every Claude session through the session's own `mcp_toggle`. A client sends
    /// `setMcpServersOff` only to a host with it, and shows no switch otherwise.
    case mcpUseInOctopod
    /// Binds presence more tightly (SEC1): a laptop attaches to a Studio terminal only with a
    /// proof of `PresenceStatement.attach` (`mc-relay`'s `attach <window> <seconds> <signature>`,
    /// answered through `authorizeAttach`); saving, editing, confirming or deleting a note
    /// needs a proof of the note statements; and a start's proof binds its agent, prompt and
    /// conversation (`PresenceStatement.start(projectPath:mode:agent:prompt:conversationId:)`).
    /// A client signs these forms only for a host with it, and the old forms otherwise.
    case boundPresence

    /// What a host built from this code announces. Listed by hand: a feature is announced
    /// only once the host serves it.
    public static let current: Set<HostFeature> = [
        .ping, .linkAck, .adaptiveAck, .structuredErrors, .structuredSessions, .confirmsInput, .signInTerminal, .runsProposedControls,
        .supervisorAssistant, .assistantEdits, .grants, .memoryView, .supervisorStreaming, .supervisorHelping,
        .messageAuthors, .agentUsage, .mcpServers, .folderTrust, .startOutcomes, .mcpUseInOctopod,
        .boundPresence,
    ]

    /// The features a snapshot line announces, read without decoding anything else.
    /// Nil when the line is not a snapshot; unknown feature names are skipped.
    public static func announced(in line: Data) -> Set<HostFeature>? {
        guard let probe = try? JSONDecoder().decode(Probe.self, from: line) else { return nil }
        return Set(probe.names.compactMap(HostFeature.init(rawValue:)))
    }

    /// `{"event":{"_1":{"snapshot":{"features":[…]}}}}`; a snapshot without the field has none.
    private struct Probe: Decodable {
        let names: [String]

        private enum Key: String, CodingKey {
            case event, payload = "_1", snapshot, features
        }

        init(from decoder: any Decoder) throws {
            let event = try decoder.container(keyedBy: Key.self).nestedContainer(keyedBy: Key.self, forKey: .event)
            let snapshot = try event.nestedContainer(keyedBy: Key.self, forKey: .payload)
                .nestedContainer(keyedBy: Key.self, forKey: .snapshot)
            names = try snapshot.decodeIfPresent([String].self, forKey: .features) ?? []
        }
    }
}

extension LineCodec {
    /// Decodes a line like `decode`, but returns nil for a well-formed message whose single
    /// case this side does not know (a newer peer's), so the link can go on. Anything else
    /// that fails to decode still throws.
    public static func decodeKnown<T: Decodable>(_ type: T.Type, from line: Data) throws -> T? {
        do {
            return try decode(type, from: line)
        } catch DecodingError.typeMismatch(let type, let context) where context.codingPath.isEmpty {
            // Synthesized enum decoding reports an unknown case as a top-level mismatch.
            guard let object = try? decode([String: JSONValue].self, from: line), object.count == 1 else {
                throw DecodingError.typeMismatch(type, context)
            }
            return nil
        }
    }
}

/// Optional abilities a client announces in its `hello` (`features`), so a newer host uses
/// them only with a client that understands them. An older host ignores the field; an older
/// client omits it, and the host then treats it as knowing none.
public enum ClientFeature: String, Sendable, CaseIterable {
    /// Reads `ServerMessage.failure`: the host sends its errors with their subject and code.
    case structuredErrors
    /// Draws `DecisionRecord.notes` on every card that offers Approve: what changes how a
    /// command runs, and what "for this session" would add. The host refuses an approval
    /// of a record with notes from a client that does not announce it.
    case notesCards
    /// Reads `ServerMessage.timelineAppend`: a streamed message's new text comes as an
    /// appended delta instead of the whole item again, and its updates are paced to the link.
    case timelineAppend
    /// Joins `ServerMessage.linePart` pieces: the host may cut a long line (a diff, a logo, a
    /// large item) into pieces, so an approval never waits behind one long line.
    case lineParts
    /// Acknowledges in steps of a tenth of a second of the link and once the host is quiet
    /// (`ReceiveCounter.step`, `Pinger.ackPoll`), a line still arriving included. Only for such a client does the host admit
    /// lines by time on a slow link (`FlowWindow.isAtFloor`): an older client acknowledges
    /// only every 8 KiB or every 2 s, and would be starved.
    case adaptiveAck
    /// Reads `ServerMessage.threadDelta` and `threadActivity`: the Supervisor's answer shows as
    /// it is written. An older client gets only the whole `threadMessage` at the end.
    case threadDeltas
    /// Reads `ServerMessage.agentUsage`. An older client is not sent it, and keeps reading
    /// Claude's limits from `HostEvent.usage`.
    case agentUsage
    /// Signs the SEC1 presence forms for a host that announces `HostFeature.boundPresence`
    /// (note changes, the bound start). The host tells a client without it, whose request it
    /// refuses for a missing or unmatched proof, to update Octopod on the laptop.
    case boundPresence

    /// What a client built from this code announces.
    public static let current: Set<ClientFeature> = [
        .structuredErrors, .notesCards, .timelineAppend, .lineParts, .adaptiveAck, .threadDeltas, .agentUsage, .boundPresence,
    ]

    /// `current` as the `hello` carries it: raw values, sorted.
    public static var announced: [String] { current.map(\.rawValue).sorted() }

    /// The features a `hello`'s list names; unknown names are skipped.
    public static func named(in names: [String]?) -> Set<ClientFeature> {
        Set((names ?? []).compactMap(ClientFeature.init(rawValue:)))
    }
}
