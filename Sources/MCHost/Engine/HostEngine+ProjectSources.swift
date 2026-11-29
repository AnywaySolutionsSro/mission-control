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
    static let worktreeNeedsGit = "A separate worktree needs a git repository: this project folder has none."

    var sourceGuard: ProjectSourceGuard { ProjectSourceGuard(home: projectHome) }

    /// Where Octopod keeps its sessions' worktrees: never suggested.
    var sessionWorktreesRoot: String { paths.root.appendingPathComponent("worktrees").path }

    /// Every configured source, scanned (after the one-time migration to explicit projects).
    func scanSources() -> ProjectScanReport {
        migrateToExplicitProjects()
        return scanner(config.projectSourceURLs(home: projectHome)).report()
    }

    func scanner(_ sources: [(source: ProjectSource, url: URL)]) -> ProjectScanner {
        ProjectScanner(sources: sources, excluded: [sessionWorktreesRoot])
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
            return [.projectSourcePreview(await previewSource(path, kind: kind, depth: depth))]
        case .addProjectSource(let path, let kind, let depth, let confirmHome, _):
            return addSource(path, kind: kind, depth: depth, confirmHome: confirmHome == true)
        case .removeProjectSource(let path, _):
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
            let scanner = scanner([entry])
            let projects = await Task.detached {
                let report = scanner.report()
                return report.projects + report.suggestions
            }.value
            return ProjectSourcePreview(
                path: path, kind: source.kind, depth: source.depth, projectCount: projects.count,
                sampleNames: Array(projects.map(\.name).prefix(ProjectSourceLimits.maxSampleNames)),
                needsConfirmation: needsConfirmation)
        }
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
        guard writeSources(sources) else { return [.error(Self.sourcesNotSaved)] }
        useProjectSources(sources)
        return announceSources()
    }

    /// Writes `sources` into the config file as it is now; false (logged) when it cannot.
    func writeSources(_ sources: [ProjectSource]) -> Bool {
        do {
            var current = try HostConfig.load(from: paths.config)
            current.setProjectSources(sources)
            try current.validate()
            try current.save(to: paths.config)
            return true
        } catch {
            log("host: saving the project sources failed: \(error)")
            return false
        }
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
