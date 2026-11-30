import Foundation
import MCProtocol

/// What New session knows of Codex's trust of one folder.
public struct FolderTrustEntry: Equatable, Sendable {
    /// The host's last answer; nil until it answers.
    public internal(set) var trust: FolderTrust?
    public internal(set) var isReading = false
    /// The confirmation of **Trust this folder in Codex** is shown.
    public internal(set) var isConfirming = false
    /// Codex is being asked to record the trust.
    public internal(set) var isRecording = false
    /// Why the trust could not be read or recorded, cleaned for display.
    public internal(set) var failure: String?
}

/// Why **Allow everything** cannot start now (`AppModel.newSessionBypassBlock`).
public enum BypassBlock: Equatable, Sendable {
    /// The host is reading Codex's trust of the folder.
    case checking
    /// Codex does not trust the folder.
    case untrusted
    /// The trust could not be read; the text says why.
    case unreadable(String)
    /// The session would run in its own new worktree: a folder Codex does not trust yet.
    case worktree
}

/// Codex folder trust in New session, New and Resume alike (CDX1, `HostFeature.folderTrust`).
/// Once Codex and a folder are picked, the host reads Codex's own record. With an untrusted
/// folder, **Allow everything** shows a note and offers **Trust this folder in Codex** and
/// **Use Rules engine instead**, and the panel never sends a start in Allow everything there.
/// The trust action shows its exact change, asks Touch ID on a laptop for that folder, asks
/// Codex, and takes the host's new reading as the answer. With an older host nothing is checked.
extension AppModel {
    static let trustUnknownText = "Codex's trust of this folder could not be read."

    /// The agent New session would run: the one picked, or the highlighted conversation's.
    var newSessionRunAgent: AgentKind? {
        newSessionMode == .start ? newSessionAgent : newSessionConversation?.agent
    }

    /// The folder whose Codex trust matters now: the picked project, when the agent is Codex
    /// and the host can read trust.
    public var newSessionTrustPath: String? {
        guard hostFeatures.contains(.folderTrust), newSessionRunAgent == .codex else { return nil }
        return newSessionProjectPath
    }

    public var newSessionTrust: FolderTrustEntry? {
        newSessionTrustPath.flatMap { folderTrust[$0] }
    }

    /// Why **Allow everything** cannot start now; nil when it can, or when another mode is picked.
    public var newSessionBypassBlock: BypassBlock? {
        guard newSessionPermissionMode == .bypass, let path = newSessionTrustPath else { return nil }
        if newSessionMode == .start, isGitProject(path), git.newSessionIsolation == .worktree { return .worktree }
        guard let entry = folderTrust[path], !entry.isReading else { return .checking }
        switch entry.trust?.state {
        case .trusted?: return nil
        case .untrusted?: return .untrusted
        case .unknown?, nil: return .unreadable(entry.failure ?? Self.trustUnknownText)
        }
    }

    /// Asks the host for the folder's trust, once per folder while the panel is open.
    public func ensureFolderTrust() {
        guard isComposingSession, connection == .connected, let path = newSessionTrustPath, folderTrust[path] == nil else { return }
        folderTrust[path] = FolderTrustEntry(isReading: true)
        onSend(.readFolderTrust(agent: .codex, projectPath: path))
    }

    /// **Check again**: forgets what was read and asks again.
    public func checkFolderTrustAgain() {
        guard let path = newSessionTrustPath, folderTrust[path]?.isRecording != true else { return }
        folderTrust[path] = nil
        ensureFolderTrust()
    }

    /// **Trust this folder in Codex…**: shows what will change. Nothing is sent yet.
    public func beginTrustFolder() {
        guard let path = newSessionTrustPath, folderTrust[path]?.trust != nil, folderTrust[path]?.isRecording == false else { return }
        folderTrust[path]?.isConfirming = true
        folderTrust[path]?.failure = nil
    }

    public func cancelTrustFolder() {
        guard let path = newSessionTrustPath else { return }
        folderTrust[path]?.isConfirming = false
    }

    /// What the confirmation shows, word for word: the folder `confirmTrustFolder` sends.
    public var trustFolderConfirmation: String? {
        newSessionTrust?.trust?.confirmation
    }

    /// The confirmed action: asks Codex (through the host) to record that it trusts exactly
    /// the folder the confirmation named. A laptop signs it with Touch ID for that folder.
    public func confirmTrustFolder() {
        guard let path = newSessionTrustPath, let entry = folderTrust[path], entry.isConfirming, let trust = entry.trust,
              trust.projectPath == path
        else { return }
        folderTrust[path]?.isConfirming = false
        folderTrust[path]?.isRecording = true
        let reason = "let Codex trust \(trust.displayPath) on the Studio"
        sendProven(.trustFolder(agent: .codex, path: path), reason: reason, declined: { [weak self] in
            self?.folderTrust[path]?.isRecording = false
        }) { proof in
            .trustFolder(agent: .codex, projectPath: path, proof: proof)
        }
    }

    /// **Use Rules engine instead**.
    public func useRulesInstead() {
        newSessionPermissionMode = .rules
    }

    /// `folderTrust`: the answer to a read or to the trust action, for a folder asked about.
    func applyFolderTrust(_ trust: FolderTrust) {
        guard trust.agent == .codex, folderTrust[trust.projectPath] != nil else { return }
        let failure = trust.failure.map { CardText.plain($0, maxLength: Limits.detail) }
        folderTrust[trust.projectPath] = FolderTrustEntry(trust: trust, failure: failure)
        // Trusted, so the note goes: what else Codex recorded is said once, here.
        if trust.isTrusted, let failure { showToast(.info, CardText.plain(failure, maxLength: Limits.toast)) }
    }

    /// A read or trust action the host refused. True when the panel shows it (no toast).
    func folderTrustFailed(_ subject: HostErrorSubject, _ message: String) -> Bool {
        guard subject.answers(RequestName.readFolderTrust, RequestName.trustFolder), let path = subject.path,
              let entry = folderTrust[path]
        else { return false }
        folderTrust[path] = FolderTrustEntry(trust: entry.trust, failure: CardText.plain(message, maxLength: Limits.detail))
        return true
    }
}
