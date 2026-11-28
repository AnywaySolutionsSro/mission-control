import Foundation
import MCProtocol

/// Finds images in a project's repository that could be its logo: app icons, `logo*`,
/// `apple-touch-icon*`, `icon*`, `favicon*`, brand images under `public/` or `assets/`, and
/// the images its README shows. Read-only and confined like every `ProjectFiles` read: no
/// symlink is followed out of the project, secret-looking names and git data are skipped,
/// and each file passes `LogoRasterizer` before it counts.
struct LogoFinder: Sendable {
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "icns", "svg"]
    static let maxDepth = 5
    /// Directory entries looked at before the walk stops.
    static let maxVisited = 6_000
    /// Files read and rasterized in one search.
    static let maxConsidered = 60
    static let maxReadmeImages = 12
    static let readmeNames = ["README.md", "readme.md", "Readme.md", "README.markdown", "README"]
    static let assetDirectories: Set<String> = ["public", "assets", "static", "resources", "images", "img"]
    static let brandWords = ["logo", "icon", "brand", "favicon"]

    let files: ProjectFiles

    // MARK: - Searching

    /// The best candidates, validated, each with its thumbnail; identical images appear once.
    func find(
        limit: Int = ProjectLogoLimits.maxCandidates, budget: Int = ProjectLogoLimits.maxCandidateBytes
    ) -> [ProjectLogoCandidate] {
        var found: [ProjectLogoCandidate] = []
        var seen: Set<String> = []
        var remaining = budget
        for path in candidatePaths().prefix(Self.maxConsidered) where found.count < limit {
            guard case .success(let thumbnail) = thumbnail(of: path), seen.insert(thumbnail.hash).inserted,
                  thumbnail.png.count <= remaining
            else { continue }
            remaining -= thumbnail.png.count
            found.append(ProjectLogoCandidate(relativePath: path, thumbnail: thumbnail.png))
        }
        return found
    }

    /// The image at `relativePath`, as a thumbnail.
    func thumbnail(of relativePath: String) -> Result<RasterizedLogo, LogoFailure> {
        load(relativePath).flatMap { source in
            LogoRasterizer.rasterize(
                source, maxPixels: ProjectLogoLimits.thumbnailPixels, maxBytes: ProjectLogoLimits.maxThumbnailBytes
            ).mapError(LogoFailure.image)
        }
    }

    /// The image at `relativePath`, as the logo it would be stored as.
    func logo(at relativePath: String) -> Result<RasterizedLogo, LogoFailure> {
        load(relativePath).flatMap { LogoRasterizer.rasterize($0).mapError(LogoFailure.image) }
    }

    /// The bytes of an image file inside the project: a relative path, an image extension,
    /// a regular file of at most `ProjectLogoLimits.maxSourceBytes` that resolves inside the root.
    func load(_ relativePath: String) -> Result<Data, LogoFailure> {
        guard !relativePath.hasPrefix("/"), relativePath.utf8.count <= ProjectLogoLimits.maxPathBytes,
              Self.isImageName(relativePath)
        else { return .failure(.file(.invalid("not an image path inside the project"))) }
        return files.resolve(relativePath)
            .flatMap { ProjectFiles.readRegularFile($0, refusingOver: ProjectLogoLimits.maxSourceBytes) }
            .mapError(LogoFailure.file)
    }

    // MARK: - Ranking

    /// Relative paths of everything worth a look, best first.
    func candidatePaths() -> [String] {
        var ranked: [(rank: Int, depth: Int, path: String)] = []
        var appIcons: [String: (size: off_t, path: String)] = [:]
        for file in imageFiles() {
            let parts = file.path.split(separator: "/").map(String.init)
            let folder = parts.dropLast().joined(separator: "/")
            if parts.dropLast().last?.lowercased().hasSuffix(".appiconset") == true {
                // One per icon set: its largest file.
                if file.size > appIcons[folder]?.size ?? -1 { appIcons[folder] = (file.size, file.path) }
            } else if let rank = Self.rank(name: parts[parts.count - 1], folders: parts.dropLast()) {
                ranked.append((rank, parts.count, file.path))
            }
        }
        ranked += appIcons.values.map { (0, 0, $0.path) }
        ranked += readmeImages().map { (3, 0, $0) }
        var seen: Set<String> = []
        return ranked.sorted { ($0.rank, $0.depth, $0.path) < ($1.rank, $1.depth, $1.path) }
            .map(\.path).filter { seen.insert($0).inserted }
    }

    /// 1 `logo*`, 2 `apple-touch-icon*`, 4 `icon*` and `appicon*`, 5 `favicon*`, 6 a brand
    /// word in the name of a file under an assets folder; nil for any other name. (0 is an
    /// app icon set, 3 an image the README shows.)
    static func rank(name: String, folders: some Sequence<String>) -> Int? {
        let base = name.lowercased()
        if base.hasPrefix("logo") { return 1 }
        if base.hasPrefix("apple-touch-icon") { return 2 }
        if base.hasPrefix("icon") || base.hasPrefix("appicon") { return 4 }
        if base.hasPrefix("favicon") { return 5 }
        let inAssets = folders.contains { assetDirectories.contains($0.lowercased()) }
        return inAssets && brandWords.contains(where: base.contains) ? 6 : nil
    }

    static func isImageName(_ path: String) -> Bool {
        imageExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    /// Image files under the root, breadth first in a stable order. Symlinks, hidden,
    /// secret-looking and build directories are not entered.
    private func imageFiles() -> [(path: String, size: off_t)] {
        var found: [(String, off_t)] = []
        var pending = [(directory: files.root, depth: 0)]
        var visited = 0
        while !pending.isEmpty, visited < Self.maxVisited {
            let (directory, depth) = pending.removeFirst()
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).sorted()
            for name in names.prefix(Self.maxVisited - visited) where Self.isVisible(name) {
                visited += 1
                let path = directory + "/" + name
                var info = stat()
                // On failure `info` stays zeroed: type 0, which matches nothing.
                _ = lstat(path, &info)
                if info.st_mode & S_IFMT == S_IFDIR, depth < Self.maxDepth {
                    pending.append((path, depth + 1))
                } else if info.st_mode & S_IFMT == S_IFREG, Self.isImageName(name) {
                    found.append((files.relative(path), info.st_size))
                }
            }
        }
        return found
    }

    /// Not hidden (but `.github`), not secret-looking, not a dependency or build folder.
    static func isVisible(_ name: String) -> Bool {
        guard !ProjectFiles.isSensitive(name), !ProjectFiles.skippedDirectories.contains(name.lowercased()) else { return false }
        return !name.hasPrefix(".") || name == ".github"
    }

    // MARK: - README

    /// Relative image paths the project's README shows (Markdown images and `<img src>`).
    func readmeImages() -> [String] {
        for name in Self.readmeNames {
            guard case .success(let path) = files.resolve(name), case .success(let data) = ProjectFiles.readRegularFile(path)
            else { continue }
            return Array(Self.imagePaths(inReadme: String(decoding: data, as: UTF8.self)).prefix(Self.maxReadmeImages))
        }
        return []
    }

    static func imagePaths(inReadme text: String) -> [String] {
        let markdown = text.matches(of: /!\[[^\]]*\]\(\s*<?([^)\s>]+)/).map { String($0.1) }
        let html = text.matches(of: /<img[^>]*?\ssrc\s*=\s*["']([^"']+)["']/.ignoresCase()).map { String($0.1) }
        return (markdown + html).compactMap(localImagePath)
    }

    /// A link as a path inside the project: no scheme, not absolute, no `..`, an image name.
    static func localImagePath(_ link: String) -> String? {
        var path = Substring(link)
        if let cut = path.firstIndex(where: { $0 == "?" || $0 == "#" }) { path = path[..<cut] }
        while path.hasPrefix("./") { path = path.dropFirst(2) }
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains(":"), !path.split(separator: "/").contains(".."),
              isImageName(String(path))
        else { return nil }
        return String(path)
    }
}

/// Why a repository image was not usable as a logo.
enum LogoFailure: Error, Equatable {
    case file(ProjectFiles.Failure)
    case image(LogoError)

    var message: String {
        switch self {
        case .file(let failure): failure.message
        case .image(let error): error.message
        }
    }
}
