import Foundation
import MCProtocol

/// The one-time move to explicit projects (P1). Before it every folder inside a source was
/// a project; after it only the projects the user added are. A config file written before
/// (`HostConfig.explicitProjects == nil`) is migrated the first time the host scans:
/// - a folder the user has worked in (a session, a supervisor idea or thread message)
///   becomes an explicit project, when `ProjectSourceGuard` accepts it as one: inside a
///   folder source, never a linked worktree, within the limits;
/// - an existing single-project source stays one, unless it is a linked worktree;
/// - everything else is left to the folders' suggestions.
/// The result is written into the config file; when that fails it still applies for this
/// run, and the next start migrates again from the file.
extension HostEngine {
    /// Supervisor tables naming the projects they belong to.
    static let projectActivityQuery = """
        SELECT project_path FROM supervisor_ideas UNION SELECT project_path FROM supervisor_messages
        """

    func migrateToExplicitProjects() {
        guard config.explicitProjects != true else { return }
        let checks = sourceGuard
        let kept = config.projectSources.filter { source in
            source.kind != .project
                || ProjectMarker.of(HostConfig.expand(source.path, home: projectHome)) != .linkedWorktree
        }
        let migrated = projectsInUse().reduce(into: kept) { sources, path in
            if case .success(let (source, _)) = checks.checkSource(path, kind: .project, depth: nil, existing: sources) {
                sources.append(source)
            }
        }
        let added = migrated.count - kept.count
        log("host: moved to explicit projects: \(added) added, \(config.projectSources.count - kept.count) worktrees dropped")
        // Written as explicit projects; applied (flag included) even when the write fails,
        // and a reload of the unchanged file then migrates again (`reconfigure`).
        _ = writeSources(migrated)
        useProjectSources(migrated)
    }

    /// The project paths with sessions, ideas or thread messages, sorted; whatever cannot
    /// be read counts as none (logged).
    func projectsInUse() -> [String] {
        var paths = Set<String>()
        do {
            paths.formUnion(try store.sessions().map(\.projectPath))
            let rows = try store.withDatabase { db in try db.query(Self.projectActivityQuery) { try $0.text(0) } }
            paths.formUnion(rows)
        } catch {
            log("host: reading the projects in use failed: \(error)")
        }
        return paths.sorted()
    }
}
