import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A read tool for any run, with a cost, that returns `returns` or refuses with `refuses`.
func fakeRead(_ name: String, cost: SupervisorTool.Cost = .none, returns: String = "", refuses: String? = nil) -> SupervisorTool {
    SupervisorTool(
        name: name, description: "fake", inputSchema: SupervisorTool.schema(), kinds: Set(SupervisorRunKind.allCases),
        needsProject: false, cost: cost,
        handler: .read { _, _ in refuses.map { .failure(ToolRefusal($0)) } ?? .success(returns) })
}

/// A proposing tool for any run that has proposals, with a cost.
func fakePropose(_ name: String, cost: SupervisorTool.Cost) -> SupervisorTool {
    SupervisorTool(
        name: name, description: "fake", inputSchema: SupervisorTool.schema(), kinds: Set(SupervisorRunKind.allCases),
        needsProject: false, cost: cost,
        handler: .propose { _, _ in .success(.replyToSession(sessionId: "s", text: "t")) })
}

/// What one run's tool calls may take: bytes, git processes and GitHub reads.
@Suite struct RunAllowanceTests {
    let chat = ToolContext(kind: .chat)

    @Test func eachKindHasItsAllowance() {
        #expect(RunAllowance(kind: .summary) == RunAllowance(bytes: 64 << 10, subprocesses: 24, external: 2))
        #expect(RunAllowance(kind: .ideas).bytes == 128 << 10)
        #expect(RunAllowance(kind: .chat).bytes == 128 << 10)
        #expect(RunAllowance(bytes: 1) == RunAllowance(bytes: 1, subprocesses: RunAllowance.subprocessesPerRun, external: 2))
    }

    /// Z3 M11: every housekeeping tool starts a scan, and a run may start `scansPerRun` of them.
    @Test func diskScansCountAgainstTheRun() async {
        for tool in HousekeepingTools.all { #expect(tool.cost == .scan) }
        let registry = SupervisorToolRegistry(tools: [fakeRead("d", cost: .scan, returns: "ok")])
        var allowance = RunAllowance(bytes: 100)
        #expect(allowance.scans == RunAllowance.scansPerRun)
        for _ in 0..<RunAllowance.scansPerRun {
            #expect(await registry.call("d", input: .null, context: chat, allowance: &allowance) == .text("ok"))
        }
        #expect(await registry.call("d", input: .null, context: chat, allowance: &allowance) == .refused(RunAllowance.noScans))
        #expect(allowance.scans == 0)
    }

    @Test func aCallSpendsItsCostAndIsRefusedWhenItIsSpent() async {
        let registry = SupervisorToolRegistry(tools: [
            fakeRead("g", cost: .subprocess, returns: "ok"), fakeRead("x", cost: .external, returns: "ok"),
        ])
        var allowance = RunAllowance(bytes: 100, subprocesses: 1, external: 0)
        #expect(await registry.call("g", input: .null, context: chat, allowance: &allowance) == .text("ok"))
        #expect(allowance == RunAllowance(bytes: 98, subprocesses: 0, external: 0))
        #expect(await registry.call("g", input: .null, context: chat, allowance: &allowance) == .refused(RunAllowance.noSubprocesses))
        #expect(await registry.call("x", input: .null, context: chat, allowance: &allowance) == .refused(RunAllowance.noExternal))
    }

    @Test func theCostIsSpentBeforeTheHandlerRunsEvenWhenItRefuses() async {
        var allowance = RunAllowance(bytes: 100, subprocesses: 2, external: 0)
        let registry = SupervisorToolRegistry(tools: [fakeRead("g", cost: .subprocess, refuses: "no")])
        #expect(await registry.call("g", input: .null, context: chat, allowance: &allowance) == .refused("no"))
        #expect(allowance.subprocesses == 1)
        #expect(allowance.bytes == 100)
    }

    @Test func anExternalReadSpendsOneAndAFreeOneNothing() async {
        let registry = SupervisorToolRegistry(tools: [fakeRead("x", cost: .external, returns: ""), fakeRead("f", returns: "abc")])
        var allowance = RunAllowance(bytes: 10, subprocesses: 0, external: 1)
        // An empty answer still takes a byte, so a run cannot loop on free calls forever.
        #expect(await registry.call("x", input: .null, context: chat, allowance: &allowance) == .text(""))
        #expect(allowance == RunAllowance(bytes: 9, subprocesses: 0, external: 0))
        #expect(await registry.call("f", input: .null, context: chat, allowance: &allowance) == .text("abc"))
        #expect(allowance == RunAllowance(bytes: 6, subprocesses: 0, external: 0))
    }

    @Test func aReadIsRefusedOnceTheBytesAreSpentAndCostsNothingThen() async {
        let registry = SupervisorToolRegistry(tools: [fakeRead("g", cost: .subprocess, returns: "0123456789")])
        var allowance = RunAllowance(bytes: 4, subprocesses: 5, external: 0)
        // The text is cut to what is left.
        guard case .text(let cut) = await registry.call("g", input: .null, context: chat, allowance: &allowance) else {
            Issue.record("not text")
            return
        }
        #expect(cut.utf8.count <= 4)
        #expect(allowance.bytes <= 0 && allowance.subprocesses == 4)
        #expect(await registry.call("g", input: .null, context: chat, allowance: &allowance) == .refused(RunAllowance.noBytes))
        #expect(allowance.subprocesses == 4)
    }

    @Test func aProposalSpendsItsCostButNoBytes() async {
        let registry = SupervisorToolRegistry(tools: [fakePropose("p", cost: .subprocess)])
        let context = ToolContext(kind: .chat, allowsProposals: true)
        var allowance = RunAllowance(bytes: 0, subprocesses: 1, external: 0)
        #expect(await registry.call("p", input: .null, context: context, allowance: &allowance)
            == .proposal(.replyToSession(sessionId: "s", text: "t")))
        #expect(await registry.call("p", input: .null, context: context, allowance: &allowance) == .refused(RunAllowance.noSubprocesses))
        #expect(await registry.call("nope", input: .null, context: context, allowance: &allowance)
            == .refused("unknown tool or missing arguments"))
    }
}
