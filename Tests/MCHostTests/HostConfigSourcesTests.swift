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
        var projects = config([])
        projects.setProjectSources((0...ProjectSourceLimits.maxProjects).map { ProjectSource(path: "/p/\($0)", kind: .project) })
        #expect(throws: HostConfigError.invalidSource("more than 200 projects")) { try projects.validate() }
        var stray = config(["~/code"])
        stray.projectSourceDetails = [ProjectSource(path: "/elsewhere", kind: .project)]
        #expect(throws: HostConfigError.invalidSource("/elsewhere")) { try stray.validate() }
        let control = config(["/a\u{7}b"])
        #expect(throws: HostConfigError.notAbsolute("/a\u{7}b")) { try control.validate() }
    }

    /// P1: a file from before explicit projects says so (nil), and is migrated once; any
    /// write of the sources writes the new format.
    @Test func explicitProjectsMarkTheNewFormat() throws {
        var config = config(["~/code"])
        #expect(config.explicitProjects == true)
        let older = Data(#"{"projectRoots":["~/code"],"ntfy":{"server":"https://ntfy.sh","topic":"t","enabled":false},"claudePath":"/c","tmuxPath":"/t"}"#.utf8)
        var decoded = try JSONDecoder().decode(HostConfig.self, from: older)
        #expect(decoded.explicitProjects == nil)
        // The setter leaves the flag alone: only the host's writers set it.
        decoded.setProjectSources(decoded.projectSources)
        #expect(decoded.explicitProjects == nil)
        config.setProjectSources([])
        let again = try JSONDecoder().decode(HostConfig.self, from: JSONEncoder().encode(config))
        #expect(again.explicitProjects == true)
    }

    /// A config the host could not read back is never written.
    @Test func aConfigTooLargeToLoadIsNotSaved() throws {
        let folder = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-cfg-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var config = config([])
        let long = "/" + String(repeating: "a", count: ProjectSourceLimits.maxPathBytes - 8)
        config.setProjectSources((0..<40).map { ProjectSource(path: long + "\($0)", kind: .project) })
        let url = folder.appendingPathComponent("config.json")
        #expect(throws: HostConfigError.tooLarge(url.path)) { try config.save(to: url) }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}
