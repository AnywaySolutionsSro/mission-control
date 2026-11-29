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
    /// Of those, the ones still expected: at most `batch` at a time, so forty projects do
    /// not put forty logos on the link at once (a logo is one large line each).
    @ObservationIgnored private(set) var inFlight: Set<String> = []
    static let batch = 4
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
        // A fetch the host answered with an error never comes back: a new list frees its place.
        inFlight = []
        fetchMissing()
    }

    func apply(_ logo: ProjectLogo) {
        requested.remove(logo.hash)
        inFlight.remove(logo.hash)
        defer { fetchMissing() }
        guard LogoRasterizer.hash(of: logo.png) == logo.hash,
              let image = LogoRasterizer.decodeStored(
                  logo.png, maxPixels: ProjectLogoLimits.maxPixels, maxBytes: ProjectLogoLimits.maxPNGBytes)
        else { return }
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
        fetchMissing()
    }

    /// Asks for logos not held and not asked for yet, a few at a time; the next ones go
    /// when these arrive.
    private func fetchMissing() {
        for (path, hash) in hashes.sorted(by: { $0.key < $1.key }) where images[hash] == nil && !requested.contains(hash) {
            guard inFlight.count < Self.batch else { return }
            requested.insert(hash)
            inFlight.insert(hash)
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
