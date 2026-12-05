import CryptoKit
import Foundation

/// Proof that a person was at the laptop when a sensitive request was made (W4-SEC2).
///
/// The laptop holds a P-256 key in its Secure Enclave that signs only after Touch ID or the
/// account password (`.userPresence`). Its public half is written into the Studio's
/// `authorized_keys` line next to the app's SSH key (`mc-relay --presence …`), so only
/// someone who could already edit that file can enroll one. The host then refuses, from a
/// connection that came in with such a line, an approval of a dangerous request, a session
/// that edits or runs without asking (started so, or switched to it), unless the message
/// carries a fresh signature over exactly that request. A copied SSH key, or a process riding the
/// laptop's connection, cannot make one.
public struct PresenceProof: Codable, Sendable, Hashable {
    /// When the laptop signed, by its clock (the host allows a little skew).
    public let signedAt: Date
    /// The DER-encoded ECDSA P-256 signature over `PresenceStatement.message(signedAt:)`.
    public let signature: Data

    public init(signedAt: Date, signature: Data) {
        self.signedAt = signedAt
        self.signature = signature
    }
}

extension PresenceProof {
    /// How `mc-relay`'s attach command starts (`RelayRequest`).
    public static let attachPrefix = "attach "

    /// The remote command that asks `mc-relay` to attach to `window` with this proof of
    /// `PresenceStatement.attach(window:)`: `attach <window> <unix seconds> <signature>`, the
    /// DER signature in base64url without padding. Only characters a remote shell passes as
    /// they are.
    public func relayAttachCommand(window: String) -> String {
        let seconds = String(Int64(signedAt.timeIntervalSince1970.rounded(.down)))
        return [Self.attachPrefix + window, seconds, PresenceKeyText.encode(signature)].joined(separator: " ")
    }
}

/// What a proof is about, so a proof for one request never fits another.
public enum PresenceStatement: Equatable, Sendable {
    /// Approving decision `id`, whose detail hashes to `detailHash` (lowercase SHA-256 hex).
    case approve(id: UUID, detailHash: String)
    /// Starting (or resuming) a session in `projectPath` in a mode that does not ask.
    /// `bound` hashes the agent, the prompt and the conversation resumed
    /// (`start(projectPath:mode:agent:prompt:conversationId:)`, SEC1 M1): a proof for one
    /// never fits another. Nil is the form an older host checks (`HostFeature.boundPresence`).
    case start(projectPath: String, mode: PermissionMode, bound: String? = nil)
    /// Attaching to the Studio terminal window `window` through `mc-relay`
    /// (`ClientMessage.authorizeAttach`, SEC1 I1): typing into that agent's own TUI.
    case attach(window: String)
    /// Saving a note with text hashing to `textHash` for `projectPath`
    /// (`ClientMessage.addSupervisorNote`): durable memory every later run reads.
    case addNote(projectPath: String, textHash: String)
    /// Replacing note `id`'s text with text hashing to `textHash` (`ClientMessage.editNote`).
    case editNote(id: UUID, textHash: String)
    /// Vouching for note `id` again (`ClientMessage.confirmNote`).
    case confirmNote(id: UUID)
    /// Deleting note `id` of `projectPath` (`ClientMessage.deleteSupervisorNote`).
    case deleteNote(projectPath: String, id: UUID)
    /// Kept for the old engine's `answerTrustPrompt`, which the host refuses (code
    /// `unavailable`) before any presence check.
    case trust(sessionId: String)
    /// Adding a project source (W4-ROOTS): what sessions and the supervisor may reach widens.
    /// `kind` nil is "detect it", `depth` as asked (nil is 1).
    case addSource(path: String, kind: ProjectSourceKind?, depth: Int)
    /// Removing a project source.
    case removeSource(path: String)
    /// Handing session `sessionId` to its agent's own TUI in a terminal ("Open in terminal"),
    /// interrupting its running turn or not: a proof for one never fits the other.
    case openInTerminal(sessionId: String, interrupt: Bool)
    /// Signing the Studio's `agent` in: Claude's sign-in in a terminal on the Studio ("Open
    /// Claude sign-in on the Studio"), or Codex's page (`beginLogin`). Either replaces the
    /// account every session of that agent runs under.
    case signIn(agent: AgentKind)
    /// Returning session `sessionId` from its terminal while the agent there still runs
    /// ("Return to Octopod"): the return ends that agent.
    case returnFromTerminal(sessionId: String)
    /// Running `command` on session `sessionId` (`ClientMessage.runCommand`), for a command
    /// that needs presence (`SessionCommand.needsPresence`). Bound to the whole command, its
    /// arguments too.
    case command(sessionId: String, command: SessionCommand)
    /// Switching session `sessionId` to `mode`, when that lets its agent do more without
    /// asking than its mode now (any switch but to a narrower mode); a proof for one session
    /// or mode never fits another.
    case setMode(sessionId: String, mode: PermissionMode)
    /// Running the hook test that thread message `messageId` proposes: the user's own hook,
    /// run on the Studio as the user. `detailHash` binds what the card showed (see
    /// `hookTest(messageId:agent:event:source:command:sample:projectFile:)`); the host builds
    /// it again from the test it stored, so a proof for other content never fits.
    case hookTest(messageId: UUID, detailHash: String)
    /// Deleting the item of cleanup record `id` from the Studio's Trash for good
    /// (`ClientMessage.purgeCleanup`): it cannot be undone.
    case purgeCleanup(id: UUID)
    /// Running the update of suggestion `suggestionId` with the `facts` its card showed
    /// (`ClientMessage.runSuggestedUpdate`): a proof for one version never fits another.
    case runUpdate(suggestionId: String, facts: String)
    /// Opening Software Update on the Studio (`ClientMessage.openSoftwareUpdate`).
    case openSoftwareUpdate
    /// Updating `agent`'s CLI on the Studio (`ClientMessage.updateAgent`): it replaces the
    /// program every session of that agent runs, and restarts the idle ones. Bound to the
    /// version `facts` the request carries, when it carries any.
    case updateAgent(agent: AgentKind, facts: String? = nil)
    /// Resuming session `sessionId`, whose mode `mode` lets its agent do more without asking
    /// than `rules` (`ClientMessage.resumeSession`).
    case resume(sessionId: String, mode: PermissionMode)
    /// Ending the agents with these `LingeringSession.id`s, in this order
    /// (`ClientMessage.endLingeringSessions`): running processes on the Studio.
    case endLingering(ids: [String])
    /// Resuming conversations without checking for terminal sessions from before the update
    /// (`ClientMessage.skipLingeringCheck`): one of them may run a conversation a second time.
    case skipLingeringCheck
    /// Applying (or, `undo`, undoing) the doctor's config change of message `messageId`,
    /// whose files' new hashes hash to `filesHash` (`configChange(messageId:undo:newHashes:)`):
    /// a proof for one message, one content, or for an apply, never fits another.
    case configChange(messageId: UUID, undo: Bool, filesHash: String)
    /// Starting brief `brief` of proposal record `proposalId`, whose content (as the host
    /// stored it) hashes to `briefHash` (`startBrief(proposalId:brief:content:)`): a proof for
    /// one brief never starts another, nor the same brief changed.
    case startBrief(proposalId: UUID, brief: Int, briefHash: String)
    /// Starting the ticked briefs `rows` of proposal record `proposalId`, in that order, with one
    /// proof: `listHash` hashes the ordered list of their content hashes
    /// (`startBriefs(proposalId:rows:contents:)`). Each row's start uses it once.
    case startBriefs(proposalId: UUID, rows: [Int], listHash: String)
    /// Giving the standing grant whose draft hashes to `draftHash` (`giveGrant(_:)`): a proof
    /// for one scope, project, goal or duration never gives another.
    case giveGrant(draftHash: String)
    /// Carrying out proposal record `proposalId` whose stored action hashes to `actionHash`
    /// (`actOnProposal(proposalId:action:)`): saving a plan, saving a note or retiring one. A
    /// proof for one record, or one content, never carries out another.
    case actOnProposal(proposalId: UUID, actionHash: String)
    /// Running the MCP change previewed under `token`, whose commands as shown hash to
    /// `commandHash` (`mcpChange(_:)`): a proof for one preview never runs another, nor the
    /// same token with other commands.
    case mcpChange(token: UUID, commandHash: String)
    /// **Trust this folder in Codex** (`ClientMessage.trustFolder`): `agent` records that it
    /// trusts `path` in its own config, where it widens what every later session there may
    /// do. A proof for one folder or agent never fits another.
    case trustFolder(agent: AgentKind, path: String)
    /// Turning MCP servers of `agent` off in Octopod (`off`), or back on
    /// (`ClientMessage.setMcpServersOff`): it changes what every session of the agent loads.
    /// `namesHash` binds the exact names (`mcpUse(agent:names:off:)`).
    case mcpUse(agent: AgentKind, off: Bool, namesHash: String)
    /// Sending text `textHash` (`message(sessionId:text:)`) to session `sessionId` from a laptop:
    /// text with an `@` mention outside the session's checkout or of a secret, or a slash
    /// command that writes the agent's configuration (`TextPresence`, SEC2). A proof for one
    /// text or session never fits another.
    case message(sessionId: String, textHash: String)
    /// Starting a session in `projectPath` in `mode` (nil: the default) with a prompt that
    /// needs a proof as a message would (`startPrompt(projectPath:mode:agent:prompt:isolation:model:effort:)`).
    /// It covers the mode, the agent and, in `runHash`, the checkout, model and effort too
    /// (SEC4): a proof for one prompt, folder, mode, agent, checkout, model or effort never
    /// fits another.
    case startPrompt(projectPath: String, mode: PermissionMode?, agent: AgentKind, promptHash: String, runHash: String)

    static let version = "mc-presence-1"

    /// The approve statement for a decision record: bound to its id, its whole detail and
    /// its notes, and to what the approval asks beyond a plain "allow once": the scope, the
    /// mode to continue in and a form's values. Each note follows the detail after a NUL (a
    /// byte neither is shown with), as in the phone's command hash, so a detail with notes
    /// never signs like one without.
    ///
    /// A plain approval (`scope` nil or `.once`, no mode, no values) signs exactly as it did
    /// before these fields existed. Any other signs its extras after `extrasMark`, which no
    /// detail or note can hold, so a proof for "once" never fits "for this session", a proof
    /// for one mode never fits another, and a proof for one set of values never fits another.
    public static func approve(
        _ record: DecisionRecord, scope: DecisionScope? = nil, form: [String: JSONValue]? = nil,
        switchMode: PermissionMode? = nil
    ) -> PresenceStatement {
        var signed = record.notes.reduce(record.detail) { $0 + "\u{0}" + $1 }
        if scope == .session || form != nil || switchMode != nil {
            let wide = scope == .session ? "session" : "once"
            signed += [extrasMark, wide, switchMode?.rawValue ?? "", form.map(formHash) ?? ""].joined(separator: "\u{0}")
        }
        return .approve(id: record.id, detailHash: hash(signed))
    }

    /// The statement for a hook test: the message id and the SHA-256 of the agent, event,
    /// source file, shown command, sample and whether it is a project's file, each after a NUL.
    public static func hookTest(
        messageId: UUID, agent: AgentKind, event: String, source: String, command: String, sample: String, projectFile: Bool
    ) -> PresenceStatement {
        let fields = [agent.rawValue, event, source, command, sample, projectFile ? "project" : "user"]
        return .hookTest(messageId: messageId, detailHash: hash(fields.joined(separator: "\u{0}")))
    }

    /// Starts the extras of an approval: two control bytes no detail or note is shown with.
    static let extrasMark = "\u{0}\u{1}extras"
    /// What values that cannot be written as JSON hash as: nothing a host computes.
    static let unreadableForm = "unreadable"

    /// A form's values as one hash: their JSON with sorted keys, so the laptop and the
    /// Studio hash the same bytes whatever order the values were filled in.
    static func formHash(_ values: [String: JSONValue]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(values) else { return unreadableForm }
        return hash(String(decoding: data, as: UTF8.self))
    }

    /// The exact bytes signed: one line, fields separated by `|`, the free-text field hashed.
    public func message(signedAt: Date) -> Data {
        let seconds = String(Int64(signedAt.timeIntervalSince1970.rounded(.down)))
        let fields: [String] = switch self {
        case .approve(let id, let detailHash): ["approve", id.uuidString.lowercased(), detailHash]
        case .start(let projectPath, let mode, nil): ["start", mode.rawValue, Self.hash(projectPath)]
        case .start(let projectPath, let mode, let bound?): ["start-bound", mode.rawValue, Self.hash(projectPath), bound]
        case .attach(let window): ["terminal-attach", Self.hash(window)]
        case .addNote(let projectPath, let textHash): ["note-add", Self.hash(projectPath), textHash]
        case .editNote(let id, let textHash): ["note-edit", id.uuidString.lowercased(), textHash]
        case .confirmNote(let id): ["note-confirm", id.uuidString.lowercased()]
        case .deleteNote(let projectPath, let id): ["note-delete", Self.hash(projectPath), id.uuidString.lowercased()]
        case .trust(let sessionId): ["trust", Self.hash(sessionId)]
        case .addSource(let path, let kind, let depth):
            ["source-add", kind?.rawValue ?? "auto", String(depth), Self.hash(path)]
        case .removeSource(let path): ["source-remove", Self.hash(path)]
        case .openInTerminal(let sessionId, let interrupt):
            ["terminal", interrupt ? "interrupt" : "no-interrupt", Self.hash(sessionId)]
        case .command(let sessionId, let command):
            ["command", command.name.rawValue, Self.hash(sessionId), Self.hash(Self.canonical(command))]
        case .signIn(let agent): ["sign-in", agent.rawValue]
        case .returnFromTerminal(let sessionId): ["terminal-return", Self.hash(sessionId)]
        case .setMode(let sessionId, let mode): ["mode", mode.rawValue, Self.hash(sessionId)]
        case .hookTest(let messageId, let detailHash): ["hook-test", messageId.uuidString.lowercased(), detailHash]
        case .purgeCleanup(let id): ["cleanup-purge", id.uuidString.lowercased()]
        case .runUpdate(let suggestionId, let facts): ["update", Self.hash(suggestionId), Self.hash(facts)]
        case .openSoftwareUpdate: ["software-update"]
        case .updateAgent(let agent, let facts): ["agent-update", agent.rawValue] + (facts.map { [Self.hash($0)] } ?? [])
        case .resume(let sessionId, let mode): ["resume", mode.rawValue, Self.hash(sessionId)]
        // Each id hashed on its own, so no list of ids signs like another.
        case .endLingering(let ids): ["lingering-end", Self.hash(ids.map(Self.hash).joined(separator: ","))]
        case .skipLingeringCheck: ["lingering-skip"]
        case .configChange(let messageId, let undo, let filesHash):
            ["config-change", undo ? "undo" : "apply", messageId.uuidString.lowercased(), filesHash]
        case .startBrief(let proposalId, let brief, let briefHash):
            ["brief-start", proposalId.uuidString.lowercased(), String(brief), briefHash]
        case .startBriefs(let proposalId, let rows, let listHash):
            ["briefs-start", proposalId.uuidString.lowercased(), String(rows.count), rows.map(String.init).joined(separator: ","), listHash]
        case .giveGrant(let draftHash): ["grant-give", draftHash]
        case .actOnProposal(let proposalId, let actionHash): ["proposal-act", proposalId.uuidString.lowercased(), actionHash]
        case .mcpChange(let token, let commandHash): ["mcp-change", token.uuidString.lowercased(), commandHash]
        case .trustFolder(let agent, let path): ["folder-trust", agent.rawValue, Self.hash(path)]
        case .mcpUse(let agent, let off, let namesHash): ["mcp-use", agent.rawValue, off ? "off" : "on", namesHash]
        case .message(let sessionId, let textHash): ["message", Self.hash(sessionId), textHash]
        case .startPrompt(let projectPath, let mode, let agent, let promptHash, let runHash):
            ["start-prompt", mode?.rawValue ?? "default", agent.rawValue, Self.hash(projectPath), promptHash, runHash]
        }
        return Data(([Self.version] + fields + [seconds]).joined(separator: "|").utf8)
    }

    /// The start statement bound to what runs (SEC1 M1, SEC4): the agent, the prompt (none is
    /// not an empty one), the conversation resumed, and the isolation, model and effort as the
    /// request carries them (nil: the host's default), each after a NUL, hashed.
    public static func start(
        projectPath: String, mode: PermissionMode, agent: AgentKind, prompt: String?, conversationId: String?,
        isolation: SessionIsolation? = nil, model: String? = nil, effort: String? = nil
    ) -> PresenceStatement {
        let fields = [agent.rawValue, prompt.map { "p" + $0 } ?? "-", conversationId.map { "c" + $0 } ?? "-"]
            + runFields(isolation: isolation, model: model, effort: effort)
        return .start(projectPath: projectPath, mode: mode, bound: hash(fields.joined(separator: "\u{0}")))
    }

    /// The statement for saving `text` as a note of `projectPath`: the text as sent, hashed.
    public static func addNote(projectPath: String, text: String) -> PresenceStatement {
        .addNote(projectPath: projectPath, textHash: hash(text))
    }

    /// The statement for giving note `id` the text `text`.
    public static func editNote(id: UUID, text: String) -> PresenceStatement {
        .editNote(id: id, textHash: hash(text))
    }

    /// The statement for sending `text`, exactly as the client sends it, to `sessionId`.
    public static func message(sessionId: String, text: String) -> PresenceStatement {
        .message(sessionId: sessionId, textHash: hash(text))
    }

    /// The statement for starting a session in `projectPath` in `mode` with `prompt`, exactly
    /// as the client sends it, for `agent`.
    public static func startPrompt(
        projectPath: String, mode: PermissionMode?, agent: AgentKind = .claude, prompt: String,
        isolation: SessionIsolation? = nil, model: String? = nil, effort: String? = nil
    ) -> PresenceStatement {
        .startPrompt(
            projectPath: projectPath, mode: mode, agent: agent, promptHash: hash(prompt),
            runHash: runHash(isolation: isolation, model: model, effort: effort))
    }

    /// The checkout, model and effort a start request carries (nil: the host's default), each
    /// after a NUL, hashed: the same fields the bound `start` signs.
    static func runHash(isolation: SessionIsolation?, model: String?, effort: String?) -> String {
        hash(runFields(isolation: isolation, model: model, effort: effort).joined(separator: "\u{0}"))
    }

    static func runFields(isolation: SessionIsolation?, model: String?, effort: String?) -> [String] {
        [isolation.map { "i" + $0.rawValue } ?? "-", model.map { "m" + $0 } ?? "-", effort.map { "e" + $0 } ?? "-"]
    }

    /// The statement for a config change whose files will have `newHashes` (each file's
    /// `ConfigFileChange.newSHA256`, in order), hashed one per line.
    public static func configChange(messageId: UUID, undo: Bool, newHashes: [String]) -> PresenceStatement {
        .configChange(messageId: messageId, undo: undo, filesHash: hash(newHashes.joined(separator: "\n")))
    }

    /// The statement for starting `content`, brief `brief` of proposal `proposalId`: its hash
    /// is the SHA-256 of the brief's JSON with sorted keys, the same bytes on both sides.
    public static func startBrief(proposalId: UUID, brief: Int, content: SessionBrief) -> PresenceStatement {
        .startBrief(proposalId: proposalId, brief: brief, briefHash: briefHash(content))
    }

    /// The statement for starting `contents`, the briefs at `rows` of proposal `proposalId`, in
    /// that order: the hash of their content hashes, one per line. A list in another order, of
    /// other rows, or with one brief changed signs differently.
    public static func startBriefs(proposalId: UUID, rows: [Int], contents: [SessionBrief]) -> PresenceStatement {
        .startBriefs(proposalId: proposalId, rows: rows, listHash: hash(contents.map(briefHash).joined(separator: "\n")))
    }

    /// The statement for giving `draft`: the SHA-256 of its JSON with sorted keys.
    public static func giveGrant(_ draft: GrantDraft) -> PresenceStatement {
        .giveGrant(draftHash: hash(sortedJSON(draft, or: unreadableForm)))
    }

    /// The statement for carrying out record `proposalId` whose action is `action`: the SHA-256
    /// of the action's JSON with sorted keys, the same bytes on both sides.
    public static func actOnProposal(proposalId: UUID, action: ThreadAction) -> PresenceStatement {
        .actOnProposal(proposalId: proposalId, actionHash: hash(sortedJSON(action, or: unreadableForm)))
    }

    /// The statement for running `preview`: the SHA-256 of its agent, project, folder, input
    /// and command lines as shown, each after a NUL. The secrets are masked in what is
    /// hashed; the host holds them under the token, which the statement also binds.
    public static func mcpChange(_ preview: McpChangePreview) -> PresenceStatement {
        let fields = [preview.agent.rawValue, preview.projectPath ?? "", preview.directory, preview.input ?? ""] + preview.displayLines
        return .mcpChange(token: preview.token, commandHash: hash(fields.joined(separator: "\u{0}")))
    }

    /// SHA-256 of a brief's JSON with sorted keys: the same bytes on both sides.
    public static func briefHash(_ content: SessionBrief) -> String {
        hash(sortedJSON(content, or: unreadableForm))
    }

    /// The command as JSON with sorted keys: the same bytes on both sides for the same command.
    static func canonical(_ command: SessionCommand) -> String {
        sortedJSON(command, or: command.name.rawValue)
    }

    /// `value` as JSON with sorted keys and unescaped slashes, or `fallback` when it cannot be
    /// encoded (a non-finite number, say).
    static func sortedJSON(_ value: some Encodable, or fallback: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return fallback }
        return String(decoding: data, as: UTF8.self)
    }

    public static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

extension PermissionMode {
    /// How much the agent may do without asking, from plan (reads only) to bypass (asks
    /// nothing). A switch to a mode of greater breadth widens what the agent may do.
    public var breadth: Int {
        switch self {
        case .plan: 0
        case .rules: 1
        case .acceptEdits: 2
        case .bypass: 3
        }
    }

    /// True when `self` lets the agent do less without asking than `other`.
    public func isNarrower(than other: PermissionMode) -> Bool {
        breadth < other.breadth
    }

    /// True when an agent run in `self` does more without asking than in `rules`: a laptop
    /// proves its presence to start, resume or wake one (`PresenceStatement.start`,
    /// `.resume`). `plan` and `rules` need no proof. Host and client use this one rule.
    public var runNeedsPresence: Bool {
        PermissionMode.rules.isNarrower(than: self)
    }
}

/// The public half of a laptop's presence key as it travels: the 64-byte raw P-256 point,
/// base64url without padding (86 characters from `[A-Za-z0-9_-]`, safe on a command line).
public enum PresenceKeyText {
    public static let length = 86
    private static let alphabet = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".unicodeScalars)

    public static func encode(_ raw: Data) -> String {
        raw.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// The raw key, or nil unless `text` is exactly a well-formed key.
    public static func decode(_ text: String) -> Data? {
        guard text.unicodeScalars.count == length, text.unicodeScalars.allSatisfy(alphabet.contains) else { return nil }
        let standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "=="
        guard let raw = Data(base64Encoded: standard), (try? P256.Signing.PublicKey(x963Representation: Data([4]) + raw)) != nil else {
            return nil
        }
        return raw
    }
}
