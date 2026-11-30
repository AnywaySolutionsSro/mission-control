import Foundation
import MCProtocol

/// What the engine keeps of the folder-trust probes: the last one queued, and how many wait.
struct TrustProbeQueue {
    var last: Task<Void, Never>?
    var waiting = 0
}

/// Codex folder trust for New session (CDX1, `HostFeature.folderTrust`):
///
/// - `readFolderTrust` reads Codex's own record of a listed project (`CodexTrustProbe.read`).
/// - `trustFolder` (**Trust this folder in Codex**, after the user's click; from a laptop with
///   a proof for exactly that folder, `PresenceStatement.trustFolder`) asks Codex itself to
///   record the trust (`CodexTrustProbe.record`) and reads it back. Octopod never writes
///   Codex's config, and never asks without that click.
///
/// Both run on a short-lived `codex app-server` with the usage probe's line (hooks off), its
/// scrubbed environment, and an empty folder of its own under `HostPaths.usageProbeDir`
/// (`codex-trust`), one probe at a time, at most `maxTrustWaiting` waiting. Only a project
/// the host lists, matched exactly, is asked about. Both answer with `folderTrust`.
extension HostEngine {
    static let trustFolderName = "codex-trust"
    static let maxTrustWaiting = 4
    static let trustAgentOnly = "Only Codex keeps a record of the folders it trusts."
    static let trustBusy = "Codex is being asked about other folders. Try again in a moment."
    static let trustUnavailable = "Codex is not installed or not signed in on the Studio."
    static let trustNotSubscription = "Codex on the Studio is not signed in with a ChatGPT subscription."
    static let trustUnsupported = "This version of Codex is not supported."
    static let trustUnaskable = "Codex can't be asked about this folder's path."
    static let trustFailed = "Codex could not be asked. The Studio's log says why."
    static let trustNotRecorded = "Codex did not record that it trusts this folder."

    func readFolderTrust(_ agent: AgentKind, _ path: String) async -> [ServerMessage] {
        await folderTrust(agent, path, record: false)
    }

    func trustFolder(_ agent: AgentKind, _ path: String) async -> [ServerMessage] {
        await folderTrust(agent, path, record: true)
    }

    private func folderTrust(_ agent: AgentKind, _ path: String, record: Bool) async -> [ServerMessage] {
        guard agent == .codex else { return [.error(Self.trustAgentOnly)] }
        guard let lifecycle else { return [.error("agent management not available")] }
        // Only a listed project, matched exactly: never an arbitrary path.
        guard let project = scanProjects().first(where: { $0.path == path }) else { return [.error(HostErrorText.unknownProject)] }
        guard CodexTrustProbe.isAskable(project.path) else { return [trustAnswer(project.path, .unknown, Self.trustUnaskable)] }
        guard trustQueue.waiting < Self.maxTrustWaiting else { return [.error(Self.trustBusy)] }
        trustQueue.waiting += 1
        let previous = trustQueue.last
        let probe = Task { () -> ServerMessage in
            await previous?.value
            return await self.runTrustProbe(project.path, record: record, lifecycle)
        }
        trustQueue.last = Task { _ = await probe.value }
        let answer = await probe.value
        trustQueue.waiting -= 1
        return [answer]
    }

    /// One probe of Codex in its own empty folder, removed afterwards.
    private func runTrustProbe(_ path: String, record: Bool, _ lifecycle: AgentLifecycle) async -> ServerMessage {
        guard let found = await lifecycle.inventory.probe(.codex), found.usable, found.loggedIn != false, let executable = found.path
        else { return trustAnswer(path, .unknown, Self.trustUnavailable) }
        let folder: URL
        do {
            folder = try Self.newProbeFolder(named: Self.trustFolderName, in: paths.usageProbeDir)
        } catch {
            log("host: the folder-trust probe's folder cannot be used: \(error)")
            return trustAnswer(path, .unknown, Self.trustFailed)
        }
        defer { try? FileManager.default.removeItem(at: folder) }
        let spec = TransportSpec(
            executable: URL(fileURLWithPath: executable), arguments: Self.codexProbeArguments,
            environment: await codexProbeEnvironment(), workingDirectory: folder)
        let transport = runtime.makeTransport(spec)
        let result = record
            ? await CodexTrustProbe.record(transport: transport, cwd: path)
            : await CodexTrustProbe.read(transport: transport, cwd: path)
        switch result {
        case .success(true):
            if record { log("host: Codex recorded that it trusts a project folder, on the user's click") }
            return trustAnswer(path, .trusted, nil)
        case .success(false):
            if record { log("host: Codex was asked to trust a project folder and did not record it") }
            return trustAnswer(path, .untrusted, record ? Self.trustNotRecorded : nil)
        case .failure(let failure):
            log("host: \(record ? "recording" : "reading") Codex's folder trust failed: \(failure)")
            return trustAnswer(path, .unknown, Self.trustText(failure))
        }
    }

    private func trustAnswer(_ path: String, _ state: FolderTrust.State, _ failure: String?) -> ServerMessage {
        .folderTrust(FolderTrust(
            agent: .codex, projectPath: path, shownPath: FolderTrust.shown(path, home: projectHome), state: state, failure: failure))
    }

    /// A probe failure in the user's words.
    static func trustText(_ failure: UsageProbeFailure) -> String {
        switch failure {
        case .unavailable: trustUnavailable
        case .notSubscription: trustNotSubscription
        case .unsupported: trustUnsupported
        case .spawn, .timedOut, .ended, .tooMuchOutput, .writeFailed, .refused, .unreadable: trustFailed
        }
    }
}
