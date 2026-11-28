import Foundation
import MCProtocol

/// Project sources (W4-ROOTS): listing, browsing, previewing, adding and removing the
/// folders and repositories projects come from, from either Mac. Every change is checked
/// by `ProjectSourceGuard`, written into the config file (read fresh, so nothing else in
/// it is lost), and announced to every client with the new scan. From a laptop a change
/// needs a presence proof (`HostEngine+Presence`).
extension HostEngine {
    static let notASource = "That folder isn’t a project source."
    static let sourcesNotSaved = "The Studio couldn’t save its settings."
    static let worktreeNeedsGit = "A separate worktree needs a git repository: this project folder has none."

    var sourceGuard: ProjectSourceGuard { ProjectSourceGuard(home: projectHome) }

    /// Every configured source, scanned.
    func scanSources() -> ProjectScanReport {
        ProjectScanner(sources: config.projectSourceURLs(home: projectHome)).report()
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
            let projects = await Task.detached { ProjectScanner(sources: [entry]).report().projects }.value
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

    func removeSource(_ path: String) -> [ServerMessage] {
        let remaining = config.projectSources.filter { $0.path != path }
        guard remaining.count < config.projectSources.count else { return [.error(Self.notASource)] }
        log("host: removed the project source \(path)")
        return saveSources(remaining)
    }

    /// Writes `sources` into the config file as it is now, then applies and announces them.
    private func saveSources(_ sources: [ProjectSource]) -> [ServerMessage] {
        do {
            var current = try HostConfig.load(from: paths.config)
            current.setProjectSources(sources)
            try current.validate()
            try current.save(to: paths.config)
        } catch {
            log("host: saving the project sources failed: \(error)")
            return [.error(Self.sourcesNotSaved)]
        }
        useProjectSources(sources)
        return announceSources()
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
