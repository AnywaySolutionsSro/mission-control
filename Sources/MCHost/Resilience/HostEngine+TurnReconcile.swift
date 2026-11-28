import Foundation
import MCProtocol

/// Turns that ended while the host was down (W4-LIVE B3). Claude's `Stop` hook found no
/// host, so the session stayed `working`. At start, each working Claude session that tmux
/// still runs is checked: its transcript's tail says whether the last turn ended
/// (`ClaudeTurnEnd`); only when it cannot tell, the pane does (no `esc to interrupt`, the
/// idle prompt). A session that reads as ended goes idle; anything else is left as it is.
extension HostEngine {
    func reconcileWorkingSessions() async {
        let candidates: [SessionInfo]
        do {
            let live = Set(try await tmux.list())
            candidates = try store.sessions().filter {
                $0.status == .working && $0.agent == .claude && live.contains($0.name)
            }
        } catch {
            log("host: could not check the sessions left working: \(error)")
            return
        }
        for session in candidates where await turnEnded(session) {
            if setStatus(of: session.id, to: .idle) != nil {
                log("host: session \(session.id) ended its turn while the host was away; now idle")
            }
        }
    }

    /// The transcript's answer, else the pane's. An unreadable pane says no.
    private func turnEnded(_ session: SessionInfo) async -> Bool {
        if let ended = transcriptTurnEnded(session) { return ended }
        do {
            let screen = try await tmux.capture(name: session.name, lines: Self.interruptCheckLines)
            return !PaneScreen(screen).looksWorking && IdlePrompt.isShowing(screen, agent: .claude)
        } catch {
            log("host: could not read the screen of session \(session.id) to reconcile it: \(error)")
            return false
        }
    }

    private func transcriptTurnEnded(_ session: SessionInfo) -> Bool? {
        guard let background else { return nil }
        let reported = (try? store.transcriptPath(sessionId: session.id)) ?? nil
        guard let transcript = background.transcript(of: session, reportedPath: reported) else { return nil }
        return ClaudeTurnEnd.read(path: transcript.path, root: background.root.path)
    }
}
