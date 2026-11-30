import Foundation
import MCProtocol

/// Project sources and explicit projects (W4-ROOTS, P1): listing, browsing, previewing,
/// adding and removing the folders that suggest projects and the projects the user added
/// (`.project` sources, added only from inside a folder), from either Mac. Every change is
/// checked by `ProjectSourceGuard`, written into the config file (read fresh, so nothing
/// else in it is lost), and announced to every client with the new scan. From a laptop a
/// change needs a presence proof (`HostEngine+Presence`). Removing a project only drops it
/// from the list: no file is touched.
extension HostEngine {
    static let notASource = "That folder isn’t a project source."
    static let sourcesNotSaved = "The Studio couldn’t save its settings."
    static let settingsFull = "The Studio’s settings file is full: remove a project or source, or use shorter paths."
    static let worktreeNeedsGit = "A separate worktree needs a git repository: this project folder has none."

    var sourceGuard: ProjectSourceGuard { ProjectSourceGuard(home: projectHome) }

    /// Where Octopod keeps its sessions' worktrees: never suggested.
    var sessionWorktreesRoot: String { paths.root.appendingPathComponent("worktrees").path }

    /// Every configured source, scanned (after the one-time migration to explicit projects).
    func scanSources() -> ProjectScanReport {
        migrateToExplicitProjects()
        return scanner(config.projectSourceURLs(home: projectHome)).report()
    }

    /// The explicit projects alone, without walking any folder: what every entry gate checks.
    func scanExplicitProjects() -> [ProjectInfo] {
        migrateToExplicitProjects()
        return scanner(explicitEntries()).report().projects
    }

    /// The explicit-project entries, expanded.
    func explicitEntries() -> [(source: ProjectSource, url: URL)] {
        config.projectSourceURLs(home: projectHome).filter { $0.source.kind == .project }
    }

    /// Never suggested: the sessions' worktrees, and the folders no project may be in
    /// (`~/Library`, which a home source would otherwise offer as a plain folder); the
    /// standard home folders (`~/Documents`, …) are not suggested themselves.
    func scanner(_ sources: [(source: ProjectSource, url: URL)]) -> ProjectScanner {
        let checks = sourceGuard
        return ProjectScanner(
            sources: sources, excluded: [sessionWorktreesRoot] + checks.refusedTrees,
            unsuggested: checks.unsuggestedFolders)
    }

    func handleSources(_ message: ClientMessage) async -> [ServerMessage] {
        switch message {
        case .listProjectSources:
            return [.projectSources(scanSources().statuses)]
        case .browseDirectory(let path):
            // Listing a large folder takes a moment: off the engine.
            let checks = sourceGuard
            return [.directoryListing(await Task.detached { checks.browse(path) }.value)]
        case .previewProjectSource(let path, let kind, let depth):
            migrateToExplicitProjects()
            return [.projectSourcePreview(await previewSource(path, kind: kind, depth: depth))]
        case .addProjectSource(let path, let kind, let depth, let confirmHome, _):
            migrateToExplicitProjects()
            return addSource(path, kind: kind, depth: depth, confirmHome: confirmHome == true)
        case .removeProjectSource(let path, _):
            migrateToExplicitProjects()
            return removeSource(path)
        default:
            return [.error("not a project source message")]
        }
    }

    /// What adding `path` would yield; changes nothing.
    func previewSource(_ path: String, kind: ProjectSourceKind?, depth: Int?) async -> ProjectSourcePreview {
        switch sourceGuard.checkSource(path, kind: kind, depth: depth, existing: config.projectSources) {
        case .failure(let refusal):
            return ProjectSourcePreview(
                path: path, kind: kind, depth: depth ?? ProjectSourceLimits.depths.lowerBound, refusal: refusal.message)
        case .success(let (source, needsConfirmation)):
            let entry = (source, URL(fileURLWithPath: HostConfig.expand(source.path, home: projectHome)))
            // The explicit projects come first, so a folder's preview leaves them out.
            let scanner = scanner(explicitEntries() + [entry])
            let found = await Task.detached { Self.previewed(scanner.report(), kind: source.kind) }.value
            return ProjectSourcePreview(
                path: path, kind: source.kind, depth: source.depth, projectCount: found.count,
                sampleNames: Array(found.names.prefix(ProjectSourceLimits.maxSampleNames)),
                needsConfirmation: needsConfirmation)
        }
    }

    /// What the previewed entry (the last scanned) adds: itself as a project, or a folder's
    /// new suggestions.
    nonisolated static func previewed(_ report: ProjectScanReport, kind: ProjectSourceKind) -> (count: Int, names: [String]) {
        guard let status = report.statuses.last else { return (0, []) }
        guard kind == .folder else {
            return (status.projectCount, [(status.source.path as NSString).lastPathComponent])
        }
        return (status.projectCount, status.suggestions.map(\.name))
    }

    func addSource(_ path: String, kind: ProjectSourceKind?, depth: Int?, confirmHome: Bool) -> [ServerMessage] {
        switch sourceGuard.checkSource(path, kind: kind, depth: depth, existing: config.projectSources) {
        case .failure(let refusal):
            return [.error(refusal.message)]
        case .success(let (source, needsConfirmation)):
            guard !needsConfirmation || confirmHome else {
                return [.error(ProjectSourceGuard.Refusal.unconfirmedHome.message)]
            }
            log("host: added the project source \(source.path) (\(source.kind.rawValue), depth \(source.depth))")
            return saveSources(config.projectSources + [source])
        }
    }

    /// Drops the source or project stored as `path` or expanding to it (a project's path as
    /// `ProjectInfo` has it).
    func removeSource(_ path: String) -> [ServerMessage] {
        let remaining = config.projectSources.filter {
            $0.path != path && HostConfig.expand($0.path, home: projectHome) != path
        }
        guard remaining.count < config.projectSources.count else { return [.error(Self.notASource)] }
        log("host: removed the project source \(path)")
        return saveSources(remaining)
    }

    /// Writes `sources` into the config file as it is now, then applies and announces them.
    private func saveSources(_ sources: [ProjectSource]) -> [ServerMessage] {
        if let problem = writeSources(sources) { return [.error(problem)] }
        useProjectSources(sources)
        return announceSources()
    }

    /// Writes `sources` into the config file as it is now, as explicit projects; why it
    /// could not (logged), or nil.
    func writeSources(_ sources: [ProjectSource]) -> String? {
        do {
            var current = try HostConfig.load(from: paths.config)
            current.setProjectSources(sources)
            current.explicitProjects = true
            try current.validate()
            try current.save(to: paths.config)
            return nil
        } catch {
            log("host: saving the project sources failed: \(error)")
            return Self.saveProblem(error)
        }
    }

    /// What the user reads when the sources can't be saved: the full file named as such.
    nonisolated static func saveProblem(_ error: any Error) -> String {
        if case HostConfigError.tooLarge = error { return settingsFull }
        return sourcesNotSaved
    }

    /// The sources and the projects, rescanned, to every client (and as the reply).
    @discardableResult
    func announceSources() -> [ServerMessage] {
        let report = scanSources()
        let messages: [ServerMessage] = [.projectSources(report.statuses), .projects(report.projects.map(withLogo))]
        messages.forEach(broadcast)
        return messages
    }
}
