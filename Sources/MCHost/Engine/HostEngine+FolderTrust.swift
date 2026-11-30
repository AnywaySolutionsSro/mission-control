import Foundation
import MCProtocol

/// What the engine keeps of the folder-trust probes: the last one queued, how many run or
/// wait, and the reads under way by folder (a second read of the same folder waits for it).
struct TrustProbeQueue {
    var last: Task<Void, Never>?
    var waiting = 0
    var reads: [String: Task<ServerMessage, Never>] = [:]
}

/// Codex folder trust for New session (CDX1, `HostFeature.folderTrust`):
///
/// - `readFolderTrust` reads Codex's own record of a listed project (`CodexTrustProbe.read`).
///   Two reads of one folder share one probe.
/// - `trustFolder` (**Trust this folder in Codex**, after the user's click; from a laptop with
///   a proof for exactly that folder, `PresenceStatement.trustFolder`) asks Codex itself to
///   record the trust (`CodexTrustProbe.record`) and reads it back. Octopod never writes
///   Codex's config, and never asks without that click. It is refused for the home folder,
///   the whole disk or a system folder (`ProjectSourceGuard.placeRefusal`), for a folder whose
///   path is not its real path (`realpath`), and for one inside a Git repository that is not
///   its top level. Any other `projects` entry Codex wrote meanwhile is reported.
///
/// Both run on a short-lived `codex app-server` with the usage probe's line (hooks off), its
/// scrubbed environment, and an empty folder of its own under `HostPaths.usageProbeDir`
/// (`codex-trust`). One probe runs at a time and at most `maxTrustWaiting - 1` more wait; a
/// read never takes the last place, which is kept for `trustFolder`. Only a project the host
/// lists, matched exactly, is asked about. Both answer with `folderTrust`, in the background
/// (`ClientMessage.answersInBackground`), so a probe never holds up a connection's next request.
extension HostEngine {
    static let trustFolderName = "codex-trust"
    /// One running and three waiting.
    static let maxTrustWaiting = 4
    static let trustAgentOnly = "Only Codex keeps a record of the folders it trusts."
    static let trustBusy = "Codex is being asked about other folders. Try again in a moment."
    static let trustUnavailable = "Codex is not installed or not signed in on the Studio."
    static let trustNotSubscription = "Codex on the Studio is not signed in with a ChatGPT subscription."
    static let trustUnsupported = "This version of Codex is not supported."
    static let trustUnaskable = "Codex can't be asked about this folder's path."
    static let trustFailed = "Codex could not be asked. The Studio's log says why."
    static let trustNotRecorded = "Codex did not record that it trusts this folder."
    static let trustLinked = "This folder's path goes through a link. Add the folder it points to as a project, and trust that."
    static let trustPlace = "Codex isn't asked to trust your home folder, the whole disk or a system folder."
    static let trustGitUnknown = "Octopod can't check this folder's Git repository, so it doesn't ask Codex to trust it."
    static let trustOtherFoldersPrefix = "Codex also recorded trust for other folders: "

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
        if record, let refusal = await recordingRefusal(project.path) { return [.error(refusal)] }
        if !record, let reading = trustQueue.reads[project.path] { return [await reading.value] }
        // A read never takes the last place: it is kept for the user's Trust.
        guard trustQueue.waiting < Self.maxTrustWaiting - (record ? 0 : 1) else { return [.error(Self.trustBusy)] }
        trustQueue.waiting += 1
        let previous = trustQueue.last
        let probe = Task { () -> ServerMessage in
            await previous?.value
            return await self.runTrustProbe(project.path, record: record, lifecycle)
        }
        trustQueue.last = Task { _ = await probe.value }
        if !record { trustQueue.reads[project.path] = probe }
        let answer = await probe.value
        trustQueue.waiting -= 1
        if !record { trustQueue.reads[project.path] = nil }
        return [answer]
    }

    /// Why Codex may not be asked to trust `path`, or nil. Codex keys trust by the folder's
    /// real path and, inside a repository, by the repository's top level: only a folder that
    /// is its own real path and either outside Git or its repository's top level is asked.
    func recordingRefusal(_ path: String) async -> String? {
        if path == projectHome || sourceGuard.placeRefusal(path) != nil { return Self.trustPlace }
        guard Self.realPath(path) == path else { return Self.trustLinked }
        switch await gitPlace(of: path) {
        case .outside, .topLevel: return nil
        case .inside(let top):
            let shown = TextSanitizer.plain(FolderTrust.shown(top, home: projectHome), maxLength: FolderTrust.maxPathBytes)
            return "This folder is inside the Git repository at \(shown). Codex trusts a repository as a whole: trust it from that project."
        case .unknown: return Self.trustGitUnknown
        }
    }

    enum GitPlace: Equatable {
        case outside, topLevel, inside(top: String), unknown
    }

    /// Where `folder` stands in Git, from the hardened git (`rev-parse --show-toplevel`).
    /// Git saying "not a git repository" is `outside`; any other failure is `unknown`.
    func gitPlace(of folder: String) async -> GitPlace {
        guard let result = try? await review.git.run(["rev-parse", "--show-toplevel"], in: folder) else { return .unknown }
        guard result.status == 0 else {
            return String(decoding: result.stderr, as: UTF8.self).contains("not a git repository") ? .outside : .unknown
        }
        let top = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
        return top == folder ? .topLevel : .inside(top: top)
    }

    /// `path` with every link resolved, or nil when it cannot be resolved.
    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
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
        guard record else { return readAnswer(path, await CodexTrustProbe.read(transport: transport, cwd: path)) }
        return recordAnswer(path, await CodexTrustProbe.record(transport: transport, cwd: path))
    }

    private func readAnswer(_ path: String, _ result: Result<Bool, UsageProbeFailure>) -> ServerMessage {
        switch result {
        case .success(let trusted): return trustAnswer(path, trusted ? .trusted : .untrusted, nil)
        case .failure(let failure):
            log("host: reading Codex's folder trust failed: \(failure)")
            return trustAnswer(path, .unknown, Self.trustText(failure))
        }
    }

    private func recordAnswer(_ path: String, _ result: Result<TrustRecording, UsageProbeFailure>) -> ServerMessage {
        switch result {
        case .success(let recording):
            log("host: Codex was asked, on the user's click, to trust a project folder: "
                + (recording.trusted ? "recorded" : "not recorded") + ", \(recording.otherFolders.count) other entries changed"
                + (recording.otherFolders.isEmpty ? "" : ": " + recording.otherFolders.joined(separator: ", ")))
            var failure = recording.trusted ? nil : Self.trustNotRecorded
            if !recording.otherFolders.isEmpty {
                let others = recording.otherFolders.map { FolderTrust.shown($0, home: projectHome) }.joined(separator: ", ")
                failure = Self.trustOtherFoldersPrefix + others + "."
            }
            return trustAnswer(path, recording.trusted ? .trusted : .untrusted, failure)
        case .failure(let failure):
            log("host: recording Codex's folder trust failed: \(failure)")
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
