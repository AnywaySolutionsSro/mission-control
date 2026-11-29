import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Spec §7a row 6: an agent that crashes. The session says so, keeps its conversation, and
/// "Resume" continues it under a new broker. What the agent wrote is quoted, never the
/// host's own words.
@Suite(.timeLimit(.minutes(1))) struct AgentCrashTests {
    static let segfault = AgentExit(status: nil, signal: SIGSEGV, reason: .crashed, stderrTail: "loading\nSegmentation fault\n")

    @Test func aCrashKeepsTheConversationAndOffersResume() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        let id = try await rig.startSession(on: host)
        let one = try #require(rig.agents.last(of: id))
        one.setRequests(open: [AgentRequestID(raw: "r1")])
        one.emit(.turnStarted(id: "t1"))
        for n in 1...3 { one.emit(.row(n)) }
        one.emit(.approval(Asked.bash("git push origin main")))
        #expect(await eventually { rig.pendingDecisions().count == 1 })
        let before = await rig.timelineIds(id, on: host)
        #expect(before == ["row-1", "row-2", "row-3"])

        one.emit(.exited(Self.segfault))
        #expect(await eventually { rig.status(id) == .errored })
        #expect(await eventually { await rig.timelineIds(id, on: host) == before + [LiveTimeline.noticePrefix + "1"] })
        #expect(rig.pendingDecisions().isEmpty)
        // The host says it crashed, until an agent runs for it again.
        #expect(await host.engine.lifecycleState(id)?.crashed == true)
        // Its journal was collected: the folder is gone once the broker let go of it.
        #expect(await eventually { rig.brokers.removed == [id] })
        #expect(rig.poster.posted.last == AttentionPush.crashedHeadline(project: "demo"))

        // Resume continues the same conversation under a new broker.
        #expect(await host.engine.handle(.resumeSession(sessionId: id)) == [])
        let two = try #require(rig.agents.last(of: id))
        #expect(two !== one)
        #expect(two.spec.conversation == .resume(id: one.spec.conversation.id))
        #expect(rig.brokers.transports.filter { $0.use == .launch }.count == 2)
        #expect(await eventually { rig.status(id) == .idle })
        #expect(await eventually { await host.engine.lifecycleState(id)?.crashed == false })
    }

    @Test func theNoticeQuotesTheAgentsLastLineCleanedAndCut() {
        #expect(HostEngine.crashNotice(stderrTail: Self.segfault.stderrTail)
            == "The agent stopped unexpectedly. It last wrote: “Segmentation fault”")
        // Escapes, direction overrides and hidden characters never reach the conversation.
        let hostile = HostEngine.crashNotice(stderrTail: "\u{1B}[2J\u{202E}evil\u{200B}\u{0007} text")
        #expect(!hostile.unicodeScalars.contains { [0x1B, 0x202E, 0x200B, 0x07].contains($0.value) })
        #expect(hostile.hasPrefix(HostEngine.crashNotice + " " + HostEngine.crashDetailLead))
        // A long line is cut; emoji and combining marks survive whole.
        let long = HostEngine.crashNotice(stderrTail: String(repeating: "é👩‍💻", count: 500))
        #expect(long.count <= HostEngine.crashNotice.count + 1 + HostEngine.crashDetailLead.count + 2 + HostEngine.maxCrashDetail)
        #expect(HostEngine.crashNotice(stderrTail: "\n \n") == HostEngine.crashNotice)
    }

    @Test func thePushNamesTheProjectAndNothingTheAgentWrote() {
        #expect(AttentionPush.crashedHeadline(project: "demo") == "demo's agent crashed · resume it in the app")
        #expect(!AttentionPush.crashedHeadline(project: "demo").contains("Segmentation"))
    }
}

extension AgentLaunchSpec.Conversation {
    /// The conversation's id, whichever way it is opened.
    var id: String {
        switch self {
        case .new(let id), .resume(let id), .fork(let id, _): id
        }
    }
}
