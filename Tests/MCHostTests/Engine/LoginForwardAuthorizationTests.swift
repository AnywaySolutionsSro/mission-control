import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A laptop's forward of the Codex sign-in's callback port (`authorizeForward`, through
/// `mc-relay`): allowed only while a sign-in this host started is under way, only for the
/// callback port of the page the host received, and only when that sign-in's own process
/// listens on it.
@Suite(.timeLimit(.minutes(2))) struct LoginForwardAuthorizationTests {
    /// The sign-in's process (4242, `ScriptedTransport.defaultIdentity`) and another program (5000).
    static let tree = "1 0\n4242 1\n5000 1\n"
    static let codexListens = "p4242\nccodex\nn127.0.0.1:1455\n"
    static let otherListens = "p5000\ncother\nn127.0.0.1:1455\n"

    func watcher(_ h: LifecycleHarness, lsof: String) -> PortWatcher {
        h.engine.makePortWatcher(runner: PortCommandRunner(ps: PortCommandRunner.ok(Self.tree), lsof: PortCommandRunner.ok(lsof)))
    }

    func prompted(_ client: StreamRecorder) async -> Bool {
        await client.waitForMessage { if case .loginPrompt = $0 { true } else { false } }
    }

    @Test func theCallbackPortIsAllowedOnlyWhileTheSignInRuns() async throws {
        let (h, _) = try LoginDriveTests.harness(codex: LoginDriveTests.script(success: nil))
        defer { h.cleanup() }
        let ports = watcher(h, lsof: Self.codexListens)
        // Before: no sign-in, nothing to forward.
        #expect(await ports.authorize(port: 1455, client: UUID()) == nil)
        let client = await h.subscribe()
        _ = await h.engine.handle(.beginLogin(agent: .codex))
        #expect(await prompted(client))
        #expect(await ports.authorize(port: 1455, client: UUID()) == .loopbackV4)
        // Only its own callback port.
        #expect(await ports.authorize(port: 1456, client: UUID()) == nil)
        // After a cancel, no more.
        _ = await h.engine.handle(.cancelLogin(agent: .codex))
        #expect(await ports.authorize(port: 1455, client: UUID()) == nil)
        #expect(await h.engine.loginCallbacks().isEmpty)
        #expect(await h.engine.scanRoots(of: HostEngine.codexLoginOwner) == [])
    }

    @Test func aCompletedSignInIsNoLongerForwarded() async throws {
        let (h, _) = try LoginDriveTests.harness()
        defer { h.cleanup() }
        let ports = watcher(h, lsof: Self.codexListens)
        let client = await h.subscribe()
        _ = await h.engine.handle(.beginLogin(agent: .codex))
        #expect(await client.waitForMessage { $0 == .loginCompleted(agent: .codex) })
        #expect(await eventually { await h.engine.loginCallbacks().isEmpty })
        #expect(await ports.authorize(port: 1455, client: UUID()) == nil)
    }

    /// Another program on the callback port is not the sign-in: refused.
    @Test func anotherProcessOnThePortIsRefused() async throws {
        let (h, _) = try LoginDriveTests.harness(codex: LoginDriveTests.script(success: nil))
        defer { h.cleanup() }
        let ports = watcher(h, lsof: Self.otherListens)
        let client = await h.subscribe()
        _ = await h.engine.handle(.beginLogin(agent: .codex))
        #expect(await prompted(client))
        #expect(await h.engine.loginCallbacks() == [LoginCallback(owner: HostEngine.codexLoginOwner, port: 1455)])
        #expect(await h.engine.scanRoots(of: HostEngine.codexLoginOwner) == [4242])
        #expect(await ports.authorize(port: 1455, client: UUID()) == nil)
        // A scan that fails finds no listener either.
        let failing = h.engine.makePortWatcher(
            runner: PortCommandRunner(ps: PortCommandRunner.ok(Self.tree), lsof: PortCommandRunner.status(2)))
        #expect(await failing.authorize(port: 1455, client: UUID()) == nil)
        _ = await h.engine.handle(.cancelLogin(agent: .codex))
    }

    /// A page without a loopback callback gives nothing to forward; an engine without
    /// lifecycle services has no sign-ins.
    @Test func noCallbackNoForward() async throws {
        let (h, _) = try LoginDriveTests.harness(codex: LoginDriveTests.script(url: "https://auth.openai.com/oauth/authorize?state=abc", success: nil))
        defer { h.cleanup() }
        let client = await h.subscribe()
        _ = await h.engine.handle(.beginLogin(agent: .codex))
        #expect(await prompted(client))
        #expect(await h.engine.loginCallbacks().isEmpty)
        _ = await h.engine.handle(.cancelLogin(agent: .codex))
        let bare = try EngineHarness()
        defer { bare.cleanup() }
        #expect(await bare.engine.loginCallbacks().isEmpty)
        #expect(await bare.engine.scanRoots(of: HostEngine.codexLoginOwner) == [])
    }

    @Test func aTokenThatIsNoLongerCurrentSetsNoCallback() async {
        let coordinator = LoginCoordinator()
        let first = await coordinator.keep(codex: NoTransport())
        _ = await coordinator.keep(codex: NoTransport())
        await coordinator.setCallback(1455, codex: first)
        #expect(await coordinator.codexCallback() == nil)
    }
}
