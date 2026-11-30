import Foundation
@testable import MCHost
import Testing
@testable import MCUI

/// The host's git reaches every part of the host from the one value the runtime was given:
/// the engine's git service (both runners), its change review, its artifact lister and the
/// supervisor's project context. Nothing looks git up on its own.
@MainActor
struct HostRuntimeGitWiringTests {
    @Test func everyPartOfTheHostRunsTheGitTheRuntimeWasGiven() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        // A git of its own, known to nothing else: nothing runs to learn it.
        let git = GitTools(git: URL(fileURLWithPath: "/opt/wired/bin/git"), gh: nil, installs: GitInstalls(known: []))
        let runtime = HostRuntime.fake(
            paths: root.paths, helpers: nil, runner: NoTmuxRunner(), git: git, loginPath: stubLoginPath())
        try await runtime.start()
        defer { runtime.stop() }
        let engine = try #require(runtime.runningEngine)
        let service = await engine.git
        let reader = await service.reader
        let writer = await service.writer
        #expect(reader.tools.installs === git.installs && writer.tools.installs === git.installs)
        #expect(reader.tools == git)
        let review = await engine.review
        #expect(review.git.installs === git.installs && review.git.git == git.git)
        let lister = await engine.artifacts.lister
        #expect(lister.tools.installs === git.installs && lister.tools == git)
        let supervisor = try #require(runtime.supervisor)
        let gatherer = await supervisor.gatherer
        #expect(gatherer.tools.installs === git.installs && gatherer.tools == git)
    }

    /// What a standing grant covers goes through the runtime's own engine, never around it.
    @Test func theSupervisorsGrantsReachTheRuntimesEngine() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let runtime = HostRuntime.fake(paths: root.paths, helpers: nil, runner: NoTmuxRunner(), loginPath: stubLoginPath())
        try await runtime.start()
        defer { runtime.stop() }
        let supervisor = try #require(runtime.supervisor)
        let answer = await supervisor.grantRequests.interrupt("s-none")
        #expect(answer != [.error(GrantRequests.noEngine)] && !answer.isEmpty)
    }
}
