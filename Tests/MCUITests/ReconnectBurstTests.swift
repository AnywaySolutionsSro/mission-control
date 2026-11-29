import Foundation
import MCProtocol
import Testing
@testable import MCHost
@testable import MCUI

/// Review rounds 2 and 3: a full request lane must not refuse an honest client. What the
/// app really sends when its link comes back is recorded from the model here, not written
/// by hand, and checked against the host's default limits lane by lane.
@MainActor
struct ReconnectBurstTests {
    /// The messages of one reconnect: the model's own (`AppModel.apply(.connected)` and what
    /// the snapshot and the project list set off), then what `AppCoordinator` adds for every
    /// connection, then the user going through every session, with its changes open.
    private func burst(projects count: Int, sessions: [SessionInfo]) -> [ClientMessage] {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        let projects = (0..<count).map {
            ProjectInfo(name: "project-\($0)", path: "/Users/me/code/project-\($0)", logoHash: "hash-\($0)")
        }
        func greet() {
            model.apply(.connected)
            model.apply(.event(seq: 1, .snapshot(sessions: sessions, pending: Fixtures.decisions)))
            model.apply(.projects(projects))
        }
        greet()
        model.openProject(projects[0].path)
        if let first = sessions.first { model.select(session: first.id) }
        model.apply(.reconnecting(attempt: 1))
        let before = sent.all.count
        greet()
        var burst = Array(sent.all[before...]) + [.listAgents, .listProjects]
        let afterGreeting = sent.all.count
        for session in sessions {
            model.select(session: session.id)
            model.openReview(sessionId: session.id)
        }
        burst += sent.all[afterGreeting...]
        return burst
    }

    @Test func whatTheAppSendsWhenItsLinkComesBackFitsEachLane() async throws {
        let messages = burst(projects: 40, sessions: Fixtures.sessions)
        #expect(messages.count >= 8)
        // The model does ask for logos, and never for more than its batch at once.
        let logos = messages.filter { if case .fetchProjectLogo = $0 { true } else { false } }
        #expect((1...ProjectLogos.batch).contains(logos.count))

        // Nothing answers while the burst arrives: every request stays queued or running.
        let never = AsyncStream<Void>.makeStream()
        let limits = ControlServer.Limits()
        let lanes = RequestLanes(limits: .init(requests: limits.requestsPerLane, bytes: limits.requestBytesPerLane)) { _, _ in
            for await _ in never.stream {}
        }
        var perLane: [Bool: (requests: Int, bytes: Int)] = [true: (0, 0), false: (0, 0)]
        for message in messages {
            let bytes = try LineCodec.encode(message).count
            let outcome = await lanes.submit(message, bytes: bytes)
            #expect(outcome != .full, "\(message) was refused")
            perLane[message.isSlowRequest]?.requests += 1
            perLane[message.isSlowRequest]?.bytes += bytes
        }
        for (slow, load) in perLane {
            // Well inside the limits, not just under them: a tenth of each.
            #expect(load.requests * 10 <= limits.requestsPerLane, "\(slow ? "slow" : "interactive") lane: \(load.requests) requests")
            #expect(load.bytes * 10 <= limits.requestBytesPerLane, "\(slow ? "slow" : "interactive") lane: \(load.bytes) bytes")
        }
        never.continuation.finish()
        await lanes.shutdown()
    }

    /// The burst grows with sessions, not with projects: logos are batched.
    @Test func theBurstDoesNotGrowWithTheNumberOfProjects() {
        let few = burst(projects: 4, sessions: Fixtures.sessions)
        let many = burst(projects: 400, sessions: Fixtures.sessions)
        #expect(few.count == many.count)
    }
}
