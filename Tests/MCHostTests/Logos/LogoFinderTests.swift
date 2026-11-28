import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A repository with images in the places logos live, and a few traps.
struct LogoRepo {
    let project: TempProject
    let files: ProjectFiles
    let finder: LogoFinder
    /// A directory beside the project, for what must stay out of reach.
    let outside: URL

    init() throws {
        project = try TempProject()
        files = try #require(ProjectFiles(root: project.root))
        finder = LogoFinder(files: files)
        outside = project.base.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    }

    func write(_ path: String, _ data: Data) throws {
        let url = project.root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    func link(_ path: String, to destination: String) throws {
        try FileManager.default.createSymbolicLink(atPath: project.root.appendingPathComponent(path).path, withDestinationPath: destination)
    }

    func cleanup() {
        project.cleanup()
    }
}

@Suite struct LogoFinderTests {
    @Test func candidatesComeBestFirstFromTheUsualPlaces() throws {
        let repo = try LogoRepo()
        defer { repo.cleanup() }
        try repo.write("favicon.png", LogoFixtures.png(seed: 1))
        try repo.write("docs/logo.svg", LogoFixtures.svg())
        try repo.write("public/apple-touch-icon.png", LogoFixtures.png(seed: 2))
        try repo.write("App/Assets.xcassets/AppIcon.appiconset/icon-16.png", LogoFixtures.png(width: 16, height: 16, seed: 3))
        try repo.write("App/Assets.xcassets/AppIcon.appiconset/icon-128.png", LogoFixtures.png(width: 128, height: 128, seed: 13))
        try repo.write("web/icon.jpg", LogoFixtures.jpeg())
        try repo.write("assets/brand-mark.png", LogoFixtures.png(seed: 4))
        try repo.write("assets/screenshot.png", LogoFixtures.png(seed: 5))
        try repo.write("docs/shot.png", LogoFixtures.png(seed: 6))
        try repo.write("art/banner.jpeg", LogoFixtures.jpeg(width: 40, height: 20))
        try repo.write(".github/logo.png", LogoFixtures.png(seed: 7))
        try repo.project.write("README.md", """
        # Demo
        ![shot](docs/shot.png "A shot") <img alt="b" SRC='./art/banner.jpeg?raw=true'>
        ![remote](https://example.com/logo.png) ![abs](/etc/logo.png) ![up](../outside/logo.png) ![doc](docs/guide.md)
        """)

        #expect(repo.finder.candidatePaths() == [
            "App/Assets.xcassets/AppIcon.appiconset/icon-128.png",
            ".github/logo.png", "docs/logo.svg",
            "public/apple-touch-icon.png",
            "art/banner.jpeg", "docs/shot.png",
            "web/icon.jpg",
            "favicon.png",
            "assets/brand-mark.png",
        ])
        let found = repo.finder.find()
        #expect(found.map(\.relativePath) == repo.finder.candidatePaths())
        for candidate in found {
            let image = try #require(LogoRasterizer.decodeStored(
                candidate.thumbnail, maxPixels: ProjectLogoLimits.thumbnailPixels, maxBytes: ProjectLogoLimits.maxThumbnailBytes))
            #expect(max(image.width, image.height) <= ProjectLogoLimits.thumbnailPixels)
        }
    }

    @Test func trapsAreLeftOut() throws {
        let repo = try LogoRepo()
        defer { repo.cleanup() }
        try repo.write("logo.png", Data("not an image at all".utf8))
        try repo.write("logo-big.png", LogoFixtures.oversized())
        try repo.write("logo.gif", Data("GIF89a".utf8))
        try repo.write("node_modules/pkg/logo.png", LogoFixtures.png(seed: 2))
        try repo.write(".cache/logo.png", LogoFixtures.png(seed: 3))
        try repo.write(".git/logo.png", LogoFixtures.png(seed: 4))
        try repo.write("secrets/logo.png", LogoFixtures.png(seed: 5))
        try repo.write("a/b/c/d/e/f/logo.png", LogoFixtures.png(seed: 6))
        try LogoFixtures.png(seed: 8).write(to: repo.outside.appendingPathComponent("logo.png"))
        try repo.link("logo-link.png", to: repo.outside.appendingPathComponent("logo.png").path)
        try repo.link("icons", to: repo.outside.path)
        try repo.write("icon.svg", LogoFixtures.svg(body: #"<use href="https://evil.example/x.svg#a"/>"#))
        try repo.write("icon-copy.png", LogoFixtures.png(seed: 9))
        try repo.write("icon.png", LogoFixtures.png(seed: 9))

        // The walk never enters hidden, dependency, secret-looking or symlinked places, and stops at its depth.
        #expect(repo.finder.candidatePaths() == ["logo-big.png", "logo.png", "icon-copy.png", "icon.png", "icon.svg"])
        // Of those only real, safe images within bounds count, and the same image once.
        #expect(repo.finder.find().map(\.relativePath) == ["icon-copy.png"])

        #expect(repo.finder.load("logo-link.png") == .failure(.file(.outside)))
        #expect(repo.finder.load("icons/logo.png") == .failure(.file(.outside)))
        #expect(repo.finder.load(repo.outside.appendingPathComponent("logo.png").path)
            == .failure(.file(.invalid("not an image path inside the project"))))
        #expect(repo.finder.load("../outside/logo.png") == .failure(.file(.outside)))
        #expect(repo.finder.load("secrets/logo.png") == .failure(.file(.sensitive)))
        #expect(repo.finder.load("README.md") == .failure(.file(.invalid("not an image path inside the project"))))
        #expect(repo.finder.load(String(repeating: "a", count: 2_000) + ".png")
            == .failure(.file(.invalid("not an image path inside the project"))))
        #expect(repo.finder.load("missing.png") == .failure(.file(.notFound)))
        #expect(repo.finder.load("logo-big.png") == .failure(.file(.tooLarge)))
        #expect(repo.finder.logo(at: "logo.png") == .failure(.image(.notAnImage)))
        #expect(repo.finder.thumbnail(of: "icon.svg") == .failure(.image(.unsafeSVG)))
        #expect(try repo.finder.logo(at: "icon.png").get().width == 32)
        #expect(LogoFailure.file(.tooLarge).message == "the file is too large")
        #expect(LogoFailure.image(.unsafeSVG).message == LogoError.unsafeSVG.message)
    }

    @Test func aSearchIsBoundedInCountAndBytes() throws {
        let repo = try LogoRepo()
        defer { repo.cleanup() }
        for n in 0..<5 {
            try repo.write("logo-\(n).png", LogoFixtures.png(seed: 10 + n * 11))
        }
        #expect(repo.finder.find().count == 5)
        #expect(repo.finder.find(limit: 2).map(\.relativePath) == ["logo-0.png", "logo-1.png"])
        let one = try repo.finder.thumbnail(of: "logo-0.png").get().png.count
        #expect(repo.finder.find(budget: one).count == 1)
        #expect(repo.finder.find(budget: 0).isEmpty)
    }

    @Test func aProjectWithoutImagesHasNoCandidates() throws {
        let repo = try LogoRepo()
        defer { repo.cleanup() }
        #expect(repo.finder.candidatePaths().isEmpty)
        #expect(repo.finder.find().isEmpty)
        // A folder that cannot be listed is passed over.
        try repo.write("locked/logo.png", LogoFixtures.png())
        let locked = repo.project.root.appendingPathComponent("locked").path
        chmod(locked, 0)
        defer { chmod(locked, 0o700) }
        #expect(repo.finder.candidatePaths().isEmpty)
        try FileManager.default.removeItem(at: repo.project.root.appendingPathComponent("README.md"))
        #expect(repo.finder.readmeImages().isEmpty)
    }

    @Test func namesAreRankedAndLinksCleaned() {
        #expect(LogoFinder.rank(name: "Logo@2x.PNG", folders: []) == 1)
        #expect(LogoFinder.rank(name: "apple-touch-icon-180.png", folders: ["public"]) == 2)
        #expect(LogoFinder.rank(name: "AppIcon.icns", folders: []) == 4)
        #expect(LogoFinder.rank(name: "favicon-32.png", folders: []) == 5)
        #expect(LogoFinder.rank(name: "our-brand.svg", folders: ["src", "Assets"]) == 6)
        #expect(LogoFinder.rank(name: "our-brand.svg", folders: ["src"]) == nil)
        #expect(LogoFinder.rank(name: "photo.png", folders: ["public"]) == nil)
        #expect(LogoFinder.localImagePath("./././a/b.png#top") == "a/b.png")
        #expect(LogoFinder.localImagePath("data:image/png;base64,AAAA") == nil)
        #expect(LogoFinder.localImagePath("?x.png") == nil)
        #expect(LogoFinder.localImagePath("a/../../b.png") == nil)
        #expect(LogoFinder.isVisible(".github") && !LogoFinder.isVisible(".vscode") && !LogoFinder.isVisible("Pods"))
        #expect(!LogoFinder.isVisible(".env.local"))
    }
}

@Suite struct ProjectLogoStoreTests {
    func directory() -> URL {
        URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-logos-" + UUID().uuidString.prefix(8))
    }

    @Test func aLogoIsKeptPerProjectAcrossRestarts() throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        try HostPaths(root: root).prepare()
        let paths = HostPaths(root: root)
        var store = ProjectLogoStore(directory: paths.logosDir)
        #expect(store.hash(of: "/p/a") == nil)
        #expect(store.png(of: "/p/a") == nil)
        let logo = try LogoRasterizer.rasterize(LogoFixtures.png()).get()
        try store.set(logo, for: "/p/a")
        #expect(store.hash(of: "/p/a") == logo.hash)
        #expect(store.png(of: "/p/a") == logo.png)
        #expect(store.hash(of: "/p/b") == nil)

        // Private: the directory is ours alone and the file is 0600, with no temporary left.
        var info = stat()
        #expect(lstat(paths.logosDir.path, &info) == 0 && info.st_mode & 0o777 == 0o700)
        #expect(lstat(store.fileURL(for: "/p/a").path, &info) == 0 && info.st_mode & 0o777 == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: paths.logosDir.path).count == 1)

        var reopened = ProjectLogoStore(directory: paths.logosDir)
        #expect(reopened.hash(of: "/p/a") == logo.hash)
        let other = try LogoRasterizer.rasterize(LogoFixtures.png(seed: 2)).get()
        try reopened.set(other, for: "/p/a")
        #expect(reopened.hash(of: "/p/a") == other.hash)
        reopened.clear("/p/a")
        #expect(reopened.hash(of: "/p/a") == nil && reopened.png(of: "/p/a") == nil)
        reopened.clear("/p/a")
    }

    @Test func nothingIsReadThroughASymlinkOrPastTheBound() throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        try HostPaths(root: root).prepare()
        var store = ProjectLogoStore(directory: HostPaths(root: root).logosDir)
        try store.set(try LogoRasterizer.rasterize(LogoFixtures.png()).get(), for: "/p/a")
        let secret = root.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: secret)
        try FileManager.default.createSymbolicLink(atPath: store.fileURL(for: "/p/linked").path, withDestinationPath: secret.path)
        #expect(store.png(of: "/p/linked") == nil)
        try Data(count: ProjectLogoLimits.maxPNGBytes + 1).write(to: store.fileURL(for: "/p/huge"))
        #expect(store.png(of: "/p/huge") == nil)
    }

    @Test func aStoreThatCannotWriteSaysSo() throws {
        let root = directory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let logo = try LogoRasterizer.rasterize(LogoFixtures.png()).get()
        // Something that is not a private directory where the logos go.
        let blocked = root.appendingPathComponent("logos")
        try Data().write(to: blocked)
        var store = ProjectLogoStore(directory: blocked)
        #expect(throws: HostPathsError.insecureDirectory(blocked.path)) { try store.set(logo, for: "/p/a") }

        let missing = root.appendingPathComponent("nowhere/x.tmp")
        #expect(throws: HostPathsError.writeFailed(missing.path)) {
            try ProjectLogoStore.replace(root.appendingPathComponent("x.png"), with: logo.png, through: missing)
        }
        // A target that cannot be replaced: the temporary file does not stay behind.
        let full = root.appendingPathComponent("full")
        try FileManager.default.createDirectory(at: full.appendingPathComponent("child"), withIntermediateDirectories: true)
        let temporary = root.appendingPathComponent("y.tmp")
        #expect(throws: HostPathsError.writeFailed(full.path)) {
            try ProjectLogoStore.replace(full, with: logo.png, through: temporary)
        }
        #expect(!FileManager.default.fileExists(atPath: temporary.path))
    }
}
