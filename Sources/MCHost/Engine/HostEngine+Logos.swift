import Foundation
import MCProtocol

/// Projects and their logos. A logo is set only by a client's `setProjectLogo` (the user's
/// click): from an image inside the project's repository, or from bytes the user picked.
/// Either is validated and rasterized here (`LogoRasterizer`) before anything is stored.
extension HostEngine {
    /// The projects under the configured roots, each with its logo's hash; nil when the
    /// roots cannot be scanned.
    func scanProjects() -> [ProjectInfo]? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        do {
            return try ProjectScanner(roots: config.projectRootURLs(home: home)).scan().map { project in
                ProjectInfo(name: project.name, path: project.path, logoHash: logos.hash(of: project.path))
            }
        } catch {
            log("host: project scan failed: \(error)")
            return nil
        }
    }

    func handleLogos(_ message: ClientMessage) async -> [ServerMessage] {
        switch message {
        case .fetchProjectLogo(let path):
            guard isKnownProject(path) else { return [.error("unknown project")] }
            guard let png = logos.png(of: path) else { return [.error("the project has no logo")] }
            return [.projectLogo(ProjectLogo(projectPath: path, hash: LogoRasterizer.hash(of: png), png: png))]
        case .findProjectLogos(let path):
            guard let finder = logoFinder(path) else { return [.error("unknown project")] }
            // Reading and decoding images takes a while: off the engine.
            let items = await Task.detached { finder.find() }.value
            return [.projectLogoCandidates(projectPath: path, items: items)]
        case .setProjectLogo(let path, let candidatePath, let image):
            return setLogo(of: path, candidatePath: candidatePath, image: image)
        default:
            return [.error("not a logo message")]
        }
    }

    private func isKnownProject(_ path: String) -> Bool {
        scanProjects()?.contains { $0.path == path } == true
    }

    /// The finder of a project the scan lists and whose root resolves.
    func logoFinder(_ path: String) -> LogoFinder? {
        guard isKnownProject(path), let files = ProjectFiles(root: URL(fileURLWithPath: path)) else { return nil }
        return LogoFinder(files: files)
    }

    /// Sets, replaces or (with neither source) clears the logo, then tells every client.
    private func setLogo(of path: String, candidatePath: String?, image: Data?) -> [ServerMessage] {
        guard let finder = logoFinder(path) else { return [.error("unknown project")] }
        let logo: RasterizedLogo?
        if let candidatePath {
            switch finder.logo(at: candidatePath) {
            case .success(let made): logo = made
            case .failure(let failure): return [.error("logo: " + failure.message)]
            }
        } else if let image {
            switch LogoRasterizer.rasterize(image) {
            case .success(let made): logo = made
            case .failure(let failure): return [.error("logo: " + failure.message)]
            }
        } else {
            logo = nil
        }
        do {
            if let logo {
                try logos.set(logo, for: path)
            } else {
                logos.clear(path)
            }
        } catch {
            log("host: storing a logo failed: \(error)")
            return [.error("logo: could not be stored")]
        }
        // The scan succeeded a moment ago (the project is known).
        let listed = [scanProjects()].compactMap { $0 }.map(ServerMessage.projects)
        listed.forEach(broadcast)
        return listed
    }
}
