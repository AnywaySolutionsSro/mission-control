import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The engine's logo requests: nothing is stored that did not pass the rasterizer, only for
/// projects the scan lists, and every client hears the change.
@Suite struct HostEngineLogoTests {
    func write(_ data: Data, _ path: String, in h: EngineHarness) throws {
        let url = URL(fileURLWithPath: h.projectPath).appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    func logo(_ replies: [ServerMessage]) -> ProjectLogo? {
        guard case .projectLogo(let logo)? = replies.first else { return nil }
        return logo
    }

    @Test func aLogoIsFoundSetServedAndCleared() async throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        try write(LogoFixtures.png(width: 512, height: 512, seed: 2), "public/logo.png", in: h)
        try write(LogoFixtures.svg(), "favicon.svg", in: h)
        let path = h.projectPath
        #expect(await h.engine.handle(.listProjects) == [.projects([ProjectInfo(name: "demo", path: path)])])
        #expect(await h.engine.handle(.fetchProjectLogo(projectPath: path)) == [.error("the project has no logo: \(path)")])

        // Find: candidates only, nothing is set.
        guard case .projectLogoCandidates(path, let items)? = await h.engine.handle(.findProjectLogos(projectPath: path)).first
        else {
            Issue.record("no candidates")
            return
        }
        #expect(items.map(\.relativePath) == ["public/logo.png", "favicon.svg"])
        #expect(await h.engine.knownProjects() == [ProjectInfo(name: "demo", path: path)])

        // The user's pick: stored at 256 pixels, and every client hears the projects again.
        let stream = await h.subscribe()
        defer { stream.cancel() }
        let replies = await h.engine.handle(.setProjectLogo(projectPath: path, candidatePath: "public/logo.png"))
        let stored = try #require(logo(await h.engine.handle(.fetchProjectLogo(projectPath: path))))
        #expect(stored.projectPath == path && stored.hash == LogoRasterizer.hash(of: stored.png))
        #expect(LogoRasterizer.decodeStored(stored.png, maxPixels: 256, maxBytes: ProjectLogoLimits.maxPNGBytes)?.width == 256)
        let listed = [ProjectInfo(name: "demo", path: path, logoHash: stored.hash)]
        #expect(replies == [.projects(listed)])
        #expect(await eventually { stream.messages.contains(.projects(listed)) })
        #expect(await h.engine.handle(.listProjects) == [.projects(listed)])

        // Bytes the user picked replace it.
        let picked = LogoFixtures.jpeg()
        #expect(await h.engine.handle(.setProjectLogo(projectPath: path, image: picked)).count == 1)
        let replaced = try #require(logo(await h.engine.handle(.fetchProjectLogo(projectPath: path))))
        #expect(replaced.hash != stored.hash)

        // Neither source: cleared.
        #expect(await h.engine.handle(.setProjectLogo(projectPath: path)) == [.projects([ProjectInfo(name: "demo", path: path)])])
        #expect(await h.engine.handle(.fetchProjectLogo(projectPath: path)) == [.error("the project has no logo: \(path)")])
    }

    @Test func whatIsNotASafeImageInsideAKnownProjectIsRefused() async throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        let path = h.projectPath
        try write(Data("#!/bin/sh\n".utf8), "logo.png", in: h)
        try write(LogoFixtures.oversized(), "icon.png", in: h)
        let outside = h.base.appendingPathComponent("outside.png")
        try LogoFixtures.png().write(to: outside)
        try FileManager.default.createSymbolicLink(
            atPath: URL(fileURLWithPath: path).appendingPathComponent("link.png").path, withDestinationPath: outside.path)

        func set(_ candidate: String) async -> [ServerMessage] {
            await h.engine.handle(.setProjectLogo(projectPath: path, candidatePath: candidate))
        }
        #expect(await set("logo.png") == [.error("logo: not a PNG, JPEG, ICNS or SVG image")])
        #expect(await set("icon.png") == [.error("logo: the file is too large")])
        #expect(await set("link.png") == [.error("logo: refused: the path is outside the project")])
        #expect(await set("../../outside.png") == [.error("logo: refused: the path is outside the project")])
        #expect(await set("missing.png") == [.error("logo: not found")])
        #expect(await set(outside.path) == [.error("logo: invalid request: not an image path inside the project")])
        #expect(await h.engine.handle(.setProjectLogo(projectPath: path, image: Data("nope".utf8)))
            == [.error("logo: not a PNG, JPEG, ICNS or SVG image")])
        #expect(await h.engine.handle(.setProjectLogo(projectPath: path, image: LogoFixtures.oversized()))
            == [.error("logo: the image is too large (1 MB at most)")])
        #expect(await h.engine.handle(.fetchProjectLogo(projectPath: path)) == [.error("the project has no logo: \(path)")])

        // Only projects the scan lists.
        let stranger = h.base.path
        #expect(await h.engine.handle(.fetchProjectLogo(projectPath: stranger)) == [.error("unknown project")])
        #expect(await h.engine.handle(.findProjectLogos(projectPath: stranger)) == [.error("unknown project")])
        #expect(await h.engine.handle(.setProjectLogo(projectPath: stranger, image: LogoFixtures.png())) == [.error("unknown project")])
        #expect(await h.engine.handleLogos(.listProjects) == [.error("not a logo message")])
    }

    @Test func aLogoThatCannotBeStoredIsReported() async throws {
        let logs = SupervisorLogs()
        let h = try EngineHarness(log: { line in logs.withLock { $0.append(line) } })
        defer { h.cleanup() }
        try Data().write(to: h.paths.logosDir)
        #expect(await h.engine.handle(.setProjectLogo(projectPath: h.projectPath, image: LogoFixtures.png()))
            == [.error("logo: could not be stored")])
        #expect(logs.withLock { $0.contains { $0.hasPrefix("host: storing a logo failed") } })
    }

    @Test func anUnreadableRootListsNothing() async throws {
        let logs = SupervisorLogs()
        let h = try EngineHarness(log: { line in logs.withLock { $0.append(line) } })
        defer { h.cleanup() }
        try FileManager.default.removeItem(at: URL(fileURLWithPath: h.projectPath).deletingLastPathComponent())
        #expect(await h.engine.knownProjects() == [])
        #expect(await h.engine.handle(.fetchProjectLogo(projectPath: h.projectPath)) == [.error("unknown project")])
    }

    // MARK: What the supervisor's tools read

    @Test func theSupervisorsAccessReadsThroughTheEngine() async throws {
        let dir = try TranscriptDir()
        let h = try EngineHarness(timeline: manualService(dir))
        defer {
            h.cleanup()
            dir.cleanup()
        }
        let session = try h.addSession()
        try dir.append("a hello\n")
        let engine = h.engine
        let access = SupervisorAppAccess.reading({ engine }, studio: .none)
        #expect(await access.usage() == nil)
        #expect(await access.git(h.projectPath)?.target == .project(path: h.projectPath))
        #expect(await access.git("/nowhere") == nil)
        #expect(await access.artifacts(session.id) != nil)
        #expect(await access.artifacts("ghost") == nil)
        #expect(await access.sessionTimeline("ghost").isEmpty)
        #expect(await access.sessionTimeline(session.id).isEmpty == false)
        // No supervisor on this engine: its own wiring reads nothing.
        #expect(await h.engine.supervisorReads(sessionId: session.id).isEmpty)

        // An engine that is gone reads as nothing at all.
        let gone = SupervisorAppAccess.reading({ nil }, studio: .none)
        #expect(await gone.usage() == nil)
        #expect(await gone.git(h.projectPath) == nil)
        #expect(await gone.artifacts(session.id) == nil)
        #expect(await gone.sessionTimeline(session.id).isEmpty)
        #expect(await gone.sessionDirectory(session.id) == nil)
        // The default reads nothing either.
        let none = SupervisorAppAccess()
        #expect(await none.usage() == nil)
        #expect(await none.git(h.projectPath) == nil)
        #expect(await none.artifacts(session.id) == nil)
        #expect(await none.sessionTimeline(session.id).isEmpty)
        #expect(await none.sessionDirectory(session.id) == nil)
    }

    @Test func withoutATimelineServiceASessionHasNoMessages() async throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        let session = try h.addSession()
        #expect(await h.engine.supervisorTimeline(sessionId: session.id).isEmpty)
    }
}
