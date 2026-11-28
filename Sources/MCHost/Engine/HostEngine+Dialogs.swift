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

/// Blind dialogs: answered at launch and when a session stalls; a stalled session on a
/// screen nobody recognises is flagged `needsTerminal` so the UI can offer the raw pane.
extension HostEngine {
    /// Looks at a session that just started, `launchPolls` times. An unrecognised screen
    /// is normal while Claude starts up, so it flags nothing here. Never a Codex session:
    /// its dialogs write the user's own configuration, so they are the user's to answer.
    func watchLaunch(of session: SessionInfo) {
        guard session.agent != .codex else { return }
        let timing = dialogTiming
        let dialogs = dialogs
        Task {
            for _ in 0..<timing.launchPolls {
                guard (try? await Task.sleep(for: timing.pollInterval)) != nil, self.isKnown(session.id) else { return }
                let outcome = await dialogs.check(name: session.name)
                self.apply(outcome, to: session.id, stalled: false)
            }
        }
    }

    /// Looks at every working session without a hook or input for `stallAfter`.
    func checkStalledSessions() async {
        let sessions: [SessionInfo]
        do {
            sessions = try store.sessions()
        } catch {
            log("host: checking for stalled sessions failed: \(error)")
            return
        }
        let now = clock()
        // Never a Codex session: its screens are not in the table, and no key is ever
        // pressed in one (HostEngine+CodexHook.swift).
        for session in sessions where session.status == .working && session.agent != .codex {
            let seen = max(session.lastActivity, lastSeen[session.id] ?? session.lastActivity)
            guard now.timeIntervalSince(seen) >= dialogTiming.stallAfter else { continue }
            apply(await dialogs.check(name: session.name), to: session.id, stalled: true)
        }
    }

    func apply(_ outcome: DialogWatcher.Outcome, to sessionId: String, stalled: Bool) {
        switch outcome {
        case .answered(let dialog):
            log("host: answered the \(dialog) dialog of session \(sessionId)")
            noteActivity(of: sessionId)
        case .busy:
            setNeedsTerminal(false, for: sessionId)
        case .unrecognised:
            if stalled { setNeedsTerminal(true, for: sessionId) }
        case .failed:
            log("host: could not look at the screen of session \(sessionId)")
        }
    }

    /// A hook or the user's input: the session is alive and no longer needs the terminal.
    func noteActivity(of sessionId: String) {
        guard isKnown(sessionId) else { return }
        lastSeen[sessionId] = clock()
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

    /// `session` as clients see it: with the in-memory needs-terminal flag, which is set for
    /// a stalled session and for a Codex session before its first hook.
    func flagged(_ session: SessionInfo) -> SessionInfo {
        session.with(needsTerminal: needsTerminal.contains(session.id) || awaitsCodexHook(session) ? true : nil)
            .with(backgroundTasks: backgroundTasks[session.id])
    }

    private func isKnown(_ sessionId: String) -> Bool {
        ((try? session(sessionId)) ?? nil) != nil
    }
}
