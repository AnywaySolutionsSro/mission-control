import CoreGraphics
import Foundation
import MCHost
import MCProtocol
import Observation

/// An image the host found that could be a project's logo, checked and decoded for the grid.
public struct LogoChoiceModel: Identifiable, Equatable, Sendable {
    /// The path as the host sent it: what is sent back when the user picks it.
    public let id: String
    /// The path, sanitized for display.
    public let label: String
    public let image: CGImage

    /// Nil when the thumbnail is not a small PNG that decodes.
    init?(_ candidate: ProjectLogoCandidate) {
        guard let image = LogoRasterizer.decodeStored(
            candidate.thumbnail, maxPixels: ProjectLogoLimits.thumbnailPixels, maxBytes: ProjectLogoLimits.maxThumbnailBytes)
        else { return nil }
        id = candidate.relativePath
        label = CardText.plain(candidate.relativePath, maxLength: AppModel.Limits.path)
        self.image = image
    }

    static func choices(_ candidates: [ProjectLogoCandidate], limit: Int) -> [LogoChoiceModel] {
        Array(candidates.prefix(limit).compactMap(LogoChoiceModel.init))
    }
}

/// "Find a logo" on a project page: searching, then the candidates (possibly none).
public struct LogoSearch: Equatable, Sendable {
    public let projectPath: String
    /// Nil while the host is still looking.
    public var choices: [LogoChoiceModel]?
}

/// The projects' logos on this client. The host names each logo by the hash of its PNG
/// (`ProjectInfo.logoHash`); a logo is fetched once per hash, checked again here (the hash
/// matches, it is a PNG within bounds, it decodes) and kept in memory by that hash.
@MainActor
@Observable
public final class ProjectLogos {
    /// Decoded logos by hash.
    public private(set) var images: [String: CGImage] = [:]
    /// Each project's logo hash, as the host last listed it.
    public private(set) var hashes: [String: String] = [:]
    /// The open "Find a logo" search, if any.
    public internal(set) var search: LogoSearch?
    /// The file importer of "Choose file…" is open.
    public var isPickingFile = false
    @ObservationIgnored var send: (ClientMessage) -> Void = { _ in }
    /// Decoded logos kept; the least recently fetched go first.
    @ObservationIgnored var cacheLimit = 256
    /// Hashes asked for on this link and not answered yet.
    @ObservationIgnored private(set) var requested: Set<String> = []
    /// The projects whose fetch is out and unanswered, oldest first: never more than
    /// `batch`, so forty projects do not put forty logos on the link at once (a logo is one
    /// large line each).
    @ObservationIgnored private(set) var inFlight: [String] = []
    /// Hashes whose fetch came back unusable. They are not asked for again until the host
    /// lists its projects again or the link is new.
    @ObservationIgnored private(set) var failed: Set<String> = []
    static let batch = 4
    /// The host's answer to a fetch for a project that has no logo (any more). A current
    /// host adds ": " and the project's path.
    static let noLogoError = "the project has no logo"
    /// Answers that may belong to a fetch but name nothing: the project is gone, or the
    /// host's lane was full. They free the oldest fetch's place and are still shown.
    static let unnamedErrors: Set<String> = ["unknown project", "too many requests"]
    @ObservationIgnored private var order: [String] = []

    init() {}

    /// The project's logo, when it has one and it has arrived.
    public func image(for projectPath: String) -> CGImage? {
        hashes[projectPath].flatMap { images[$0] }
    }

    public func hasLogo(_ projectPath: String) -> Bool {
        hashes[projectPath] != nil
    }

    // MARK: Reducers

    /// The host listed its projects: remember each logo's hash and fetch the ones not held.
    func update(_ projects: [ProjectInfo]) {
        hashes = projects.reduce(into: [:]) { result, project in result[project.path] = project.logoHash }
        // A new list is a new chance for what failed. Fetches still out keep their places.
        requested.subtract(failed)
        failed = []
        fetchMissing()
    }

    func apply(_ logo: ProjectLogo) {
        requested.remove(logo.hash)
        // The answer frees its project's place, usable or not.
        inFlight.removeAll { $0 == logo.projectPath }
        defer { fetchMissing() }
        guard LogoRasterizer.hash(of: logo.png) == logo.hash,
              let image = LogoRasterizer.decodeStored(
                  logo.png, maxPixels: ProjectLogoLimits.maxPixels, maxBytes: ProjectLogoLimits.maxPNGBytes)
        else {
            fail(logo.projectPath)
            return
        }
        images[logo.hash] = image
        order.removeAll { $0 == logo.hash }
        order.append(logo.hash)
        for stale in order.dropLast(cacheLimit) {
            images[stale] = nil
        }
        order = Array(order.suffix(cacheLimit))
    }

    /// The link came back: whatever was asked for on the old one is asked for again.
    func linkRestored() {
        requested = []
        inFlight = []
        failed = []
        fetchMissing()
    }

    /// The host answered a fetch with "no logo". A current host names the project, and that
    /// fetch's place is freed. An older host does not; fetches are answered in the order
    /// sent, so it is taken for the oldest one out. True when it was one of ours.
    func noteError(_ text: String) -> Bool {
        if Self.unnamedErrors.contains(text), let oldest = inFlight.first {
            // It may not be about a logo at all, so it is not swallowed: only the place is
            // freed, and the logo is asked for again after the next list.
            inFlight.removeFirst()
            fail(oldest)
            fetchMissing()
            return false
        }
        guard text.hasPrefix(Self.noLogoError) else { return false }
        let named = text.dropFirst(Self.noLogoError.count + 2)
        guard let path = text == Self.noLogoError ? inFlight.first : inFlight.first(where: { $0 == named }) else { return false }
        inFlight.removeAll { $0 == path }
        fail(path)
        fetchMissing()
        return true
    }

    /// The host's structured error answering the fetch for `path`: its place is freed, and
    /// it is not asked for again for now.
    func noteFailure(of path: String) {
        guard inFlight.contains(path) else { return }
        inFlight.removeAll { $0 == path }
        fail(path)
        fetchMissing()
    }

    /// The fetch for `path` did not give a usable logo: not asked for again for now.
    private func fail(_ path: String) {
        guard let hash = hashes[path] else { return }
        requested.insert(hash)
        failed.insert(hash)
    }

    /// Asks for logos not held and not asked for yet, a few at a time; the next ones go
    /// when these arrive.
    private func fetchMissing() {
        for (path, hash) in hashes.sorted(by: { $0.key < $1.key }) where images[hash] == nil && !requested.contains(hash) {
            guard inFlight.count < Self.batch else { return }
            requested.insert(hash)
            inFlight.append(path)
            send(.fetchProjectLogo(projectPath: path))
        }
    }

    func beginSearch(_ projectPath: String) {
        search = LogoSearch(projectPath: projectPath, choices: nil)
    }

    func apply(candidates: [ProjectLogoCandidate], of projectPath: String) {
        guard search?.projectPath == projectPath else { return }
        search?.choices = LogoChoiceModel.choices(candidates, limit: ProjectLogoLimits.maxCandidates)
    }

    func endSearch() {
        search = nil
    }
}
