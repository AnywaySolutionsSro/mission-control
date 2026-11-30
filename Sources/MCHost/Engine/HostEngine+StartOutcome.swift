import Foundation
import MCProtocol

/// How a start (`startSession`) or a resume (`resumeConversation`) is answered (CDX1,
/// `HostFeature.startOutcomes`): `sessionStarted` once its agent runs, or a `failure` with
/// its coded `reason` and the reason in plain, fixed words. Never the agent's own text.
extension HostEngine {
    /// The plain words of a failed start or resume: why, and what the user can do.
    static func untrustedFolderText(_ folder: String) -> String {
        "Codex doesn't trust \(folder), so it refuses Allow everything there."
    }

    /// The answer to a start or resume that failed after its session was stored. `folder`
    /// is where its agent was to run (the project, or the session's own worktree).
    func startFailure(_ error: any Error, folder: String, resume: Bool) -> ServerMessage {
        let reason = Self.startFailureReason(error)
        let message: String
        if reason == .untrustedFolder {
            let shown = TextSanitizer.plain(FolderTrust.shown(folder, home: projectHome), maxLength: FolderTrust.maxPathBytes)
            message = Self.untrustedFolderText(shown)
        } else {
            message = (resume ? Self.resumeFailed : Self.startFailed) + Self.startFailureDetail(error)
        }
        return .failure(HostError(.failed, message: message, reason: reason))
    }

    /// The coded reason of a failed start: what the user can act on, else `agentFailed`.
    static func startFailureReason(_ error: any Error) -> StartFailureReason {
        switch error {
        case is WorktreeFailure: return .worktree
        case let failure as AgentFailure:
            switch failure {
            case .refused(CodexSession.untrustedFolder): return .untrustedFolder
            case .handshakeFailed(CodexSession.notSignedIn): return .signInRequired
            case .apiKeyInUse: return .apiKeyInUse
            case .versionUnsupported: return .unsupportedVersion
            default: return .agentFailed
            }
        default: return .agentFailed
        }
    }

    /// What the user is told beside "could not start session": a worktree's reason, or the
    /// agent's failure in fixed words. Never the agent's own text.
    static func startFailureDetail(_ error: any Error) -> String {
        switch error {
        case let failure as WorktreeFailure: ": " + failure.message
        case let failure as AgentFailure where failure == .handshakeFailed(CodexSession.notSignedIn): ": " + notSignedInText
        case let failure as AgentFailure: ": " + failure.message
        default: ""
        }
    }

    static let notSignedInText = "Codex is not signed in on the Studio."
}
