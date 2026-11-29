import Foundation
import MCProtocol

/// When the host looks for blind dialogs (`DialogWatcher`).
public struct DialogTiming: Sendable, Equatable {
    /// Between two looks at a starting session.
    public var pollInterval: Duration
    /// How many looks a session gets after it starts.
    public var launchPolls: Int
    /// A working session with no hook or input for this long counts as stalled.
    public var stallAfter: TimeInterval
    /// How long Claude gets to redraw after the user's interrupt before its pane is read.
    public var interruptSettle: Duration

    public init(
        pollInterval: Duration, launchPolls: Int, stallAfter: TimeInterval, interruptSettle: Duration = .seconds(1)
    ) {
        self.pollInterval = pollInterval
        self.launchPolls = launchPolls
        self.stallAfter = stallAfter
        self.interruptSettle = interruptSettle
    }

    /// Every 500 ms for the first 20 s; stalled after 10 s without a sign of life; an
    /// interrupted pane is read after 1 s.
    public static let standard = DialogTiming(pollInterval: .milliseconds(500), launchPolls: 40, stallAfter: 10)
}

/// What the host remembers about its sessions' dialogs. Kept in memory: after a restart
/// the next look finds a waiting dialog again, and nothing is answered meanwhile.
struct DialogState {
    /// Sessions whose agent has run: a hook other than its start or its status line came.
    /// From then on the pane shows the agent's own output, and no dialog is answered.
    var ran: Set<String> = []
    /// The trust question each session shows (`SessionInfo.trustPrompt`).
    var trust: [String: TrustPrompt] = [:]
    /// Counts each session's signs of life (hooks, input). A look at the pane that began
    /// before the latest one read an older screen.
    var signs: [String: Int] = [:]

    mutating func forget(_ sessionId: String) {
        ran.remove(sessionId)
        trust[sessionId] = nil
        signs[sessionId] = nil
    }
}

/// Blind dialogs. The host answers a launch dialog only while the session is starting
/// and its agent has not run yet; a trust question becomes a card the user answers
/// (`HostEngine+Trust`); a stalled session is only looked at, and one on a screen nobody
/// recognises is flagged `needsTerminal` so the UI can offer the raw pane.
extension HostEngine {
    /// Hooks that say nothing about the agent having run a turn.
    static let launchHooks: Set<HookKind> = [.sessionStart, .statusLine]

    /// Looks at a session that just started, `launchPolls` times. An unrecognised screen
    /// is normal while an agent starts up, so it flags nothing here.
    func watchLaunch(of session: SessionInfo) {
        let timing = dialogTiming
        Task {
            for _ in 0..<timing.launchPolls {
                guard (try? await Task.sleep(for: timing.pollInterval)) != nil, self.isKnown(session.id) else { return }
                await self.lookAtLaunch(of: session)
            }
        }
    }

    /// One look at a starting session. Claude's launch dialogs are answered until its agent
    /// runs, the bypass confirmation only in a session started in bypass mode. A Codex pane
    /// is only read: its dialogs write the user's own configuration (`CodexDialog`).
    func lookAtLaunch(of session: SessionInfo) async {
        guard session.agent != .codex else {
            await lookForCodexDialog(in: session)
            return
        }
        await look(at: session, stalled: false) { [self] in await launchPermit(for: session) }
    }

    /// What the host may answer in a starting session now: nothing once its agent has run,
    /// or once it is gone (retiring forgets that it ran).
    func launchPermit(for session: SessionInfo) -> DialogWatcher.Permit {
        DialogWatcher.Permit(
            launching: isKnown(session.id) && !dialogState.ran.contains(session.id),
            bypass: session.permissionMode == .bypass)
    }

    /// Reads the pane and applies what it shows, unless a hook or input came while it was
    /// read: that is newer than the screen, so a trust question it showed is not raised
    /// again. A dialog the look answered is still logged.
    func look(
        at session: SessionInfo, stalled: Bool, permit: @escaping @Sendable () async -> DialogWatcher.Permit
    ) async {
        let signs = dialogState.signs[session.id]
        let outcome = await dialogs.check(name: session.name, permit: permit)
        switch outcome {
        case .answered:
            // Keys went out: that is logged whatever came meanwhile.
            break
        default:
            guard dialogState.signs[session.id] == signs else { return }
        }
        apply(outcome, to: session.id, stalled: stalled)
    }

    /// Any hook but a session's start and status line means its agent ran: what the pane
    /// shows from now on may be the agent's own text.
    func noteRun(_ envelope: HookEnvelope) {
        guard !Self.launchHooks.contains(envelope.kind) else { return }
        dialogState.ran.insert(envelope.sessionId)
    }

    /// Looks at every working session without a hook or input for `stallAfter`, and at
    /// every Codex session still waiting for its first hook. Looks only: no key is pressed.
    func checkStalledSessions() async {
        let sessions: [SessionInfo]
        do {
            sessions = try store.sessions()
        } catch {
            log("host: checking for stalled sessions failed: \(error)")
            return
        }
        let now = clock()
        // A driven session has no screen to look at.
        for session in sessions where session.drive == nil {
            guard session.agent != .codex else {
                await lookForCodexDialog(in: session)
                continue
            }
            guard session.status == .working else { continue }
            let seen = max(session.lastActivity, lastSeen[session.id] ?? session.lastActivity)
            guard now.timeIntervalSince(seen) >= dialogTiming.stallAfter else { continue }
            await look(at: session, stalled: true) { .none }
        }
    }

    func apply(_ outcome: DialogWatcher.Outcome, to sessionId: String, stalled: Bool) {
        switch outcome {
        case .answered(let dialog):
            log("host: answered the \(dialog) dialog of session \(sessionId)")
            noteActivity(of: sessionId)
        case .busy:
            setTrustPrompt(nil, for: sessionId)
            setNeedsTerminal(false, for: sessionId)
        case .awaitsUser(DialogTable.trustFolder.id):
            setTrustPrompt(.folder, for: sessionId)
        case .awaitsUser, .unrecognised:
            setTrustPrompt(nil, for: sessionId)
            if stalled { setNeedsTerminal(true, for: sessionId) }
        case .failed:
            log("host: could not look at the screen of session \(sessionId)")
        }
    }

    /// A hook or the user's input: the session is alive, no longer needs the terminal and
    /// shows no trust question.
    func noteActivity(of sessionId: String) {
        guard isKnown(sessionId) else { return }
        lastSeen[sessionId] = clock()
        dialogState.signs[sessionId, default: 0] += 1
        setTrustPrompt(nil, for: sessionId)
        setNeedsTerminal(false, for: sessionId)
    }

    /// Announces a change of the flag; a session that is gone is not flagged, and a change
    /// that cannot be announced is not made.
    func setNeedsTerminal(_ flag: Bool, for sessionId: String) {
        let previous = needsTerminal
        guard flag != previous.contains(sessionId) else { return }
        do {
            guard let session = try session(sessionId) else { return }
            if flag { needsTerminal.insert(sessionId) } else { needsTerminal.remove(sessionId) }
            try emit(.sessionUpdated(session))
            if flag { notify(.needsTerminal, session: session) }
        } catch {
            needsTerminal = previous
            log("host: announcing that session \(sessionId) needs its terminal failed: \(error)")
        }
    }

    /// `session` as clients see it: with the trust question it shows, and the
    /// needs-terminal flag, which is set for a stalled session, for a Codex session before
    /// its first hook and while a trust question waits (the terminal can always answer it,
    /// and a client that predates the card still learns where to look).
    func flagged(_ session: SessionInfo) -> SessionInfo {
        let shown = session.with(backgroundTasks: backgroundTasks[session.id])
            .with(restriction: drive.restrictions[session.id])
        // A driven session has no screen: it never needs its terminal and shows no trust question.
        guard session.drive == nil else { return shown }
        let trust = dialogState.trust[session.id]
        let needsUser = needsTerminal.contains(session.id) || awaitsCodexHook(session) || trust != nil
        return shown.with(needsTerminal: needsUser ? true : nil).with(trustPrompt: trust)
    }

    func isKnown(_ sessionId: String) -> Bool {
        ((try? session(sessionId)) ?? nil) != nil
    }
}
