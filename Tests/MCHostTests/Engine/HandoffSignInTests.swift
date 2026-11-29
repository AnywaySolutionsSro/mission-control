import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// Claude's sign-in in a visible terminal window, and the hand-off's fixed words.
@Suite(.timeLimit(.minutes(5))) struct HandoffSignInTests {
    // MARK: Sign-in in a terminal

    @Test func theSignInOpensWhereTheUserCanSeeIt() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        #expect(await t.engine.signInTerminalIsOpen(.claude) == false)
        let name = try await t.engine.openSignInTerminal(.claude)
        // On the sessions' tmux server, under a name `mc-relay` lets a laptop attach to.
        #expect(name == "login-claude")
        #expect(name.utf8.count <= 64 && name.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") })
        #expect(t.tmux.commands.last?.suffix(3) == ["/opt/claude/bin/claude", "auth", "login"])
        let call = try #require(t.h.runner.calls.last { $0.first == "new-session" })
        #expect(call.contains("BROWSER=/usr/bin/true"))
        #expect(call.contains(t.h.paths.root.path))
        #expect(!call.joined(separator: " ").contains("never-passed-on"))
        #expect(await t.engine.signInTerminalIsOpen(.claude) == true)
        // Pressed again while it is open: the same window, nothing restarted.
        #expect(try await t.engine.openSignInTerminal(.claude) == name)
        #expect(t.tmux.commands.count == 1)
        // It is no session's window: the tick leaves it alone.
        try await t.engine.reconcileSessions()
        #expect(t.tmux.windows == [name])
        #expect(await t.engine.closeSignInTerminal(.claude))
        #expect(t.tmux.windows.isEmpty)
        #expect(await t.engine.signInTerminalIsOpen(.claude) == false)
    }

    @Test func twoPressesAtOnceOpenOneSignIn() async throws {
        let gate = PathGate()
        let t = try await HandoffHarness(sessionPath: PathSource { await gate.pass(); return "/login/bin" })
        defer { t.h.cleanup() }
        let engine = t.engine
        // The first open is held while it reads the login shell's PATH; the second arrives.
        let first = Task { try? await engine.openSignInTerminal(.claude) }
        #expect(await eventually { gate.arrived == 1 })
        let second = Task { try? await engine.openSignInTerminal(.claude) }
        for _ in 0..<50 { await Task.yield() }
        // It did not start an open of its own.
        #expect(gate.arrived == 1)
        gate.open()
        #expect(await first.value == "login-claude")
        #expect(await second.value == "login-claude")
        #expect(t.tmux.commands.count == 1)
        #expect(t.order.all.filter { $0 == "tmux.new-session" }.count == 1)
        let call = try #require(t.h.runner.calls.last { $0.first == "new-session" })
        #expect(call.contains { $0.hasPrefix("PATH=") && $0 != "PATH=/usr/bin:/bin" })
        // A failure reaches both, and a later press starts afresh.
        _ = await engine.closeSignInTerminal(.claude)
        t.tmux.set { $0.failing = ["new-session"] }
        async let a = Result { () async throws(HandoffRefusal) in try await engine.openSignInTerminal(.claude) }
        async let b = Result { () async throws(HandoffRefusal) in try await engine.openSignInTerminal(.claude) }
        #expect(await [a, b] == [.failure(.terminal), .failure(.terminal)])
        t.tmux.set { $0.failing = [] }
        #expect(try await engine.openSignInTerminal(.claude) == "login-claude")
    }

    @Test func aSignInThatCannotOpenIsRefusedInFixedWords() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        await #expect(throws: HandoffRefusal.agentMissing) { try await t.engine.openSignInTerminal(.codex) }
        t.tmux.set { $0.failing = ["new-session"] }
        await #expect(throws: HandoffRefusal.terminal) { try await t.engine.openSignInTerminal(.claude) }
        #expect(t.tmux.windows.isEmpty)
        t.tmux.set { $0.failing = ["list-sessions"] }
        #expect(await t.engine.signInTerminalIsOpen(.claude) == nil)
        #expect(await t.engine.closeSignInTerminal(.claude) == false)
    }

    @Test func everyFailureIsToldInFixedWords() {
        #expect(HandoffRefusal(.stillDriven) == .stillDriven)
        #expect(HandoffRefusal(.alreadyOpen) == .alreadyOpen)
        #expect(HandoffRefusal(.noConversation) == .noConversation)
        #expect(HandoffRefusal(.agentMissing) == .agentMissing)
        #expect(HandoffRefusal(.tmux(TerminalHandoff.stillRunningCode)) == .stillRunning)
        // Whatever else tmux did, its own words are never the user's.
        for code in [TerminalHandoff.listCode, TerminalHandoff.startCode, TerminalHandoff.stillOpenCode, "\u{1B}[31mtmux's own"] {
            #expect(HandoffRefusal(.tmux(code)) == .terminal)
        }
    }

    @Test func theRegistryHandsOutTheLiveAgentsPump() throws {
        var registry = SessionRegistry()
        let task = Task {}
        try registry.insert(HandoffAgent(order: OrderLog()), pump: task, for: "a")
        #expect(registry.pump("a") == task)
        #expect(registry.pump("b") == nil)
        registry.remove("a")
        #expect(registry.pump("a") == nil)
    }
}
