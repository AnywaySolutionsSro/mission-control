import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// W4-SEC2 (R1 G8-1): the phone may approve only a request whose hook ran inside the
/// session's own checkout. A shell that has wandered off (`cd ~`, a link out of the
/// project) turns a harmless-looking test run into one somewhere else.
@Suite(.timeLimit(.minutes(2))) struct PhoneHookCwdTests {
    /// The push offers Deny alone, and even a verified approve for the exact command is refused.
    private func expectDenyOnly(_ rig: PhoneRig, _ envelope: HookEnvelope) async throws {
        let (task, record) = try await rig.pending(envelope)
        let push = try await rig.push()
        #expect(push.buttons.map(\.label) == ["Deny"])
        #expect(push.body == "demo · Bash needs you — open on laptop to approve")
        let hash = PhoneToken.commandHash(of: record.detail)
        #expect(await rig.h.engine.decideFromPhone(id: record.id, verdict: .allow, commandHash: hash) == .notApprovable)
        #expect(try rig.stored(record).status == .pending)
        #expect(await rig.service.receive(try #require(push.token("Deny"))) == .decided(.deny))
        _ = await task.value
    }

    @Test func aTestRunInTheProjectIsStillApprovable() async throws {
        let rig = try PhoneRig()
        await rig.install()
        let sub = rig.h.projectPath + "/Tests"
        try FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: true)
        let (task, record) = try await rig.pending(rig.bash("npm test unit", cwd: sub))
        #expect(try await rig.push().buttons.map(\.label) == ["Approve", "Deny"])
        let hash = PhoneToken.commandHash(of: record.detail)
        #expect(await rig.h.engine.decideFromPhone(id: record.id, verdict: .allow, commandHash: hash) == .decided)
        #expect(await task.value.verdict == .allow)
        await rig.finish()
    }

    @Test(arguments: ["/tmp", "/", "/Users", "relative/dir", ""])
    func aHookOutsideTheProjectOffersOnlyDeny(_ cwd: String) async throws {
        let rig = try PhoneRig()
        await rig.install()
        try await expectDenyOnly(rig, rig.bash("npm test unit", cwd: cwd))
        await rig.finish()
    }

    @Test func aHookThatClimbsOutWithDotDotOffersOnlyDeny() async throws {
        let rig = try PhoneRig()
        await rig.install()
        try await expectDenyOnly(rig, rig.bash("npm test unit", cwd: rig.h.projectPath + "/../.."))
        await rig.finish()
    }

    @Test func aSiblingWithTheSamePrefixIsOutside() async throws {
        let rig = try PhoneRig()
        await rig.install()
        let sibling = rig.h.projectPath + "-evil"
        try FileManager.default.createDirectory(atPath: sibling, withIntermediateDirectories: true)
        try await expectDenyOnly(rig, rig.bash("npm test unit", cwd: sibling))
        await rig.finish()
    }

    @Test func aLinkFromTheProjectToElsewhereOffersOnlyDeny() async throws {
        let rig = try PhoneRig()
        await rig.install()
        let link = rig.h.projectPath + "/home"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: NSHomeDirectory())
        try await expectDenyOnly(rig, rig.bash("npm test unit", cwd: link))
        await rig.finish()
    }

    @Test func aHookWithoutACwdOffersOnlyDeny() async throws {
        let rig = try PhoneRig()
        await rig.install()
        try await expectDenyOnly(rig, rig.h.permission(input: .object(["command": .string("npm test unit")])))
        await rig.finish()
    }

    @Test func theCheckIsLexicalAndNeverResolvesTheRoot() {
        let root = URL(fileURLWithPath: "/p/demo")
        #expect(HostEngine.hookRanInside(URL(fileURLWithPath: "/p/demo"), root: root))
        #expect(HostEngine.hookRanInside(URL(fileURLWithPath: "/p/demo/a/b"), root: root))
        #expect(!HostEngine.hookRanInside(URL(fileURLWithPath: "/p/demo/../x"), root: root))
        #expect(!HostEngine.hookRanInside(URL(fileURLWithPath: "/p/demox"), root: root))
        #expect(!HostEngine.hookRanInside(nil, root: root))
    }

    @Test func aPushIsDenyOnlyWhenTheHookWasOutsideWhateverTheCommand() {
        let record = DecisionRecord(
            id: UUID(), sessionId: "s-1", requestId: UUID().uuidString, toolName: "Bash",
            headline: "demo · Bash: npm test", detail: "npm test", status: .pending, decidedBy: nil, reason: nil,
            createdAt: Date(), decidedAt: nil, ruleReason: HostEngine.undecidedReason)
        #expect(PhoneScope.offer(for: record, project: "demo", hookInProject: true).mayApprove)
        let outside = PhoneScope.offer(for: record, project: "demo", hookInProject: false)
        #expect(!outside.mayApprove)
        #expect(outside.text == "demo · Bash needs you — open on laptop to approve")
    }
}
