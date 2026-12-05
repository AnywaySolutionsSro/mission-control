import Foundation
import MCClient
import MCProtocol
import Testing
@testable import MCUI

/// Z3 I-1, end to end through `HostConnection.deliver` and the coordinator: a verdict the
/// host refuses brings its card back on a client that is caught up, on a laptop and on the
/// Studio's own window, and the reply never swallows a real event.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(15)))
struct RefusedVerdictCardTests {
    let center = FakeNotificationCenter()

    private func run(_ role: AppRole) -> (AppModel, ScriptedChannel, AppCoordinator, Task<Void, Never>) {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        let channel = ScriptedChannel()
        let coordinator = AppCoordinator(
            role: role, model: model,
            makeConnection: { _ in
                HostConnection(makeChannel: { channel }, sleep: { _ in try await Task.sleep(for: .milliseconds(5)) }, heartbeat: .calm)
            },
            host: nil,
            notifications: NotificationRouter(center: center, model: model, isAppActive: { false }, onOpen: {}))
        return (model, channel, coordinator, Task { await coordinator.start() })
    }

    private func card(_ number: Int) -> DecisionRecord {
        Fixtures.decision(number, session: "s-7f3a", headline: "Card \(number)", detail: "echo \(number)", age: 0)
    }

    @Test(arguments: [AppRole.client, .host])
    func aRefusedVerdictsCardComesBackAndNoEventIsLost(role: AppRole) async throws {
        let (model, channel, coordinator, running) = run(role)
        let first = Fixtures.decisions[0]
        #expect(await eventually { model.connection == .connected && model.pending.count == 3 })
        // Caught up: the client's last seq is the host's.
        channel.push(.event(seq: 2, .decisionCreated(card(30))))
        #expect(await eventually { model.pending.contains { $0.id == card(30).id } })

        model.decide(id: first.id, verdict: .allow)
        #expect(!model.pending.contains { $0.id == first.id })
        #expect(await eventually { channel.writes.contains(.decide(id: first.id, verdict: .allow, message: nil)) })
        channel.push(.error("Not approved: the presence proof is stale."))
        channel.push(.decisionState(first))
        #expect(await eventually { model.pending.contains { $0.id == first.id } })

        // The reply arrives before the event the host numbered next: both are applied.
        channel.push(.decisionState(first))
        channel.push(.event(seq: 3, .decisionCreated(card(31))))
        #expect(await eventually { model.pending.contains { $0.id == card(31).id } })

        // A pending record older than a resolution the client saw brings nothing back.
        channel.push(.event(seq: 4, .decisionResolved(Fixtures.resolved(first, .denied))))
        channel.push(.decisionState(first))
        channel.push(.event(seq: 5, .decisionCreated(card(32))))
        #expect(await eventually { model.pending.contains { $0.id == card(32).id } })
        #expect(!model.pending.contains { $0.id == first.id })

        await coordinator.stop()
        await running.value
    }
}
