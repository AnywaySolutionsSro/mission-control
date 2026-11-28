import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// W4-ROOTS: project sources in the config file stay readable by an older app (paths in
/// `projectRoots`), with their kind and depth beside them only when they differ.
struct HostConfigSourcesTests {
    private func config(_ roots: [String]) -> HostConfig {
        HostConfig(projectRoots: roots, ntfy: NtfyConfig(topic: "t"), claudePath: "/c", tmuxPath: "/t")
    }

    @Test func sourcesRoundTripThroughRootsAndDetails() throws {
        var config = config(["~/code"])
        #expect(config.projectSources == [ProjectSource(path: "~/code")])
        config.setProjectSources([ProjectSource(path: "~/code"), ProjectSource(path: "~/cad", kind: .project), ProjectSource(path: "/w", depth: 2)])
        #expect(config.projectRoots == ["~/code", "~/cad", "/w"])
        #expect(config.projectSourceDetails == [ProjectSource(path: "~/cad", kind: .project), ProjectSource(path: "/w", depth: 2)])
        let decoded = try JSONDecoder().decode(HostConfig.self, from: JSONEncoder().encode(config))
        #expect(decoded.projectSources == config.projectSources)
        #expect(decoded.projectSourceURLs(home: "/Users/me").map(\.url.path) == ["/Users/me/code", "/Users/me/cad", "/w"])
        config.setProjectSources([ProjectSource(path: "~/code")])
        #expect(config.projectSourceDetails == nil)
        try config.validate()
    }

    @Test func invalidSourcesAreRefused() {
        let tooMany = config((0...ProjectSourceLimits.maxSources).map { "/r/\($0)" })
        #expect(throws: HostConfigError.invalidSource("more than 32 project sources")) { try tooMany.validate() }
        var stray = config(["~/code"])
        stray.projectSourceDetails = [ProjectSource(path: "/elsewhere", kind: .project)]
        #expect(throws: HostConfigError.invalidSource("/elsewhere")) { try stray.validate() }
        let control = config(["/a\u{7}b"])
        #expect(throws: HostConfigError.notAbsolute("/a\u{7}b")) { try control.validate() }
    }
}
