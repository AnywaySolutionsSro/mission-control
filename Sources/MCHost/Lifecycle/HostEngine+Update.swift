import Foundation
import MCProtocol

/// Updating an agent from anywhere (research lifecycle.md §3, §7.4).
///
/// - Claude installs updates itself in the background and keeps the versions running
///   sessions use; "update" restarts the idle sessions whose agent runs an older build.
/// - Codex: `codex update` replaces the binary every Codex session's agent runs, so it runs
///   only while every Codex session is between turns; then each live agent starts again on
///   its conversation. A session without a live agent starts on the new version when it is
///   next used.
extension HostEngine {
    /// The bounded tail of a failed update's output that clients see.
    static let maxUpdateMessage = 300

    func updateAgent(_ agent: AgentKind, _ lifecycle: AgentLifecycle) async -> [ServerMessage] {
        guard agent == .claude || agent == .codex else { return [.error("unknown agent")] }
        guard lifecycleRuntime.updating.insert(agent).inserted else { return [.error("update already running")] }
        if agent == .codex {
            await updateCodex(lifecycle)
        } else {
            await restartOutdatedClaude(lifecycle)
        }
        lifecycleRuntime.updating.remove(agent)
        return []
    }

    private func restartOutdatedClaude(_ lifecycle: AgentLifecycle) async {
        broadcast(.agentUpdate(agent: .claude, phase: .started, message: nil))
        await refreshInventory(lifecycle)
        var restarted = 0
        var waiting = 0
        for session in storedSessions(of: .claude) where await lifecycleState(of: session).restartAvailable {
            // Only a live agent is restarted, and only between turns; the others start on
            // the installed build when they are next used.
            guard registry.session(session.id) != nil else { continue }
            guard isSettled(session) else {
                waiting += 1
                continue
            }
            if await restartSession(session.id, lifecycle).isEmpty { restarted += 1 }
        }
        let version = await lifecycle.inventory.probe(.claude)?.version?.description ?? "the installed version"
        let message = "Restarted \(restarted) session(s) on \(version)"
            + (waiting > 0 ? "; \(waiting) session(s) that are not idle can restart once they are." : ".")
        broadcast(.agentUpdate(agent: .claude, phase: .succeeded, message: message))
    }

    private func updateCodex(_ lifecycle: AgentLifecycle) async {
        let codexSessions = storedSessions(of: .codex)
        let working = codexSessions.filter { !isSettled($0) }.count
        guard working == 0 else {
            let message = "\(working) Codex session(s) are working; update once they are idle."
            broadcast(.agentUpdate(agent: .codex, phase: .failed, message: message))
            return
        }
        guard let path = await executablePath(.codex, lifecycle) else {
            broadcast(.agentUpdate(agent: .codex, phase: .failed, message: "Codex is not installed."))
            return
        }
        broadcast(.agentUpdate(agent: .codex, phase: .started, message: nil))
        let result = try? await lifecycle.updateRunner.run(URL(fileURLWithPath: path), ["update"], stdin: nil)
        guard let result, result.status == 0 else {
            log("host: codex update failed (status \(result.map { String($0.status) } ?? "none"))")
            broadcast(.agentUpdate(agent: .codex, phase: .failed, message: Self.updateFailure(result)))
            return
        }
        await refreshInventory(lifecycle)
        var resumed = 0
        for session in codexSessions where registry.session(session.id) != nil {
            if await restartSession(session.id, lifecycle).isEmpty { resumed += 1 }
        }
        let version = await lifecycle.inventory.probe(.codex)?.version?.description ?? "the new version"
        broadcast(.agentUpdate(
            agent: .codex, phase: .succeeded,
            message: "Codex \(version); restarted \(resumed) running session(s)."))
    }

    /// The end of the update's error output (else its output), as plain text.
    static func updateFailure(_ result: ProcessResult?) -> String {
        guard let result else { return "The update did not finish." }
        let output = result.stderr.isEmpty ? result.stdout : result.stderr
        let text = TextSanitizer.plain(String(decoding: output.suffix(4_096), as: UTF8.self), maxLength: 4_096)
        let tail = String(text.suffix(maxUpdateMessage))
        return tail.isEmpty ? "The update failed." : tail
    }
}
