import Foundation
import MCProtocol

/// Projects and their logos. A logo is set only by a client's `setProjectLogo` (the user's
/// click): from an image inside the project's repository, or from bytes the user picked.
/// Either is validated and rasterized here (`LogoRasterizer`) before anything is stored.
extension HostEngine {
    /// The explicit projects (P1), each with its logo's hash; no folder is walked for them.
    /// One that is gone yields none (Settings › Projects says why).
    func scanProjects() -> [ProjectInfo] {
        scanExplicitProjects().map(withLogo)
    }

    func withLogo(_ project: ProjectInfo) -> ProjectInfo {
        ProjectInfo(name: project.name, path: project.path, logoHash: logos.hash(of: project.path), hasGit: project.hasGit)
    }

    func handleLogos(_ message: ClientMessage) async -> [ServerMessage] {
        switch message {
        case .fetchProjectLogo(let path):
            guard isKnownProject(path) else { return [.error(HostErrorText.unknownProject)] }
            // The path rides along so the client knows which of its fetches this answers.
            guard let png = logos.png(of: path) else { return [.error("\(HostErrorText.noLogo): \(path)")] }
            return [.projectLogo(ProjectLogo(projectPath: path, hash: LogoRasterizer.hash(of: png), png: png))]
        case .findProjectLogos(let path):
            guard let finder = logoFinder(path) else { return [.error(HostErrorText.unknownProject)] }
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
        scanProjects().contains { $0.path == path }
    }

    /// The finder of a project the scan lists and whose root resolves.
    func logoFinder(_ path: String) -> LogoFinder? {
        guard isKnownProject(path), let files = ProjectFiles(root: URL(fileURLWithPath: path)) else { return nil }
        return LogoFinder(files: files)
    }

    /// Sets, replaces or (with neither source) clears the logo, then tells every client.
    private func setLogo(of path: String, candidatePath: String?, image: Data?) -> [ServerMessage] {
        guard let finder = logoFinder(path) else { return [.error(HostErrorText.unknownProject)] }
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
        let listed = ServerMessage.projects(scanProjects())
        broadcast(listed)
        return [listed]
    }
}
