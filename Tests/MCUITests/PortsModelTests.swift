import AppKit
import Foundation
import MCClient
import MCProtocol
import SwiftUI
import Synchronization
import Testing
@testable import MCUI

/// Records opened URLs instead of opening a browser.
final class RecordingOpener: URLOpening {
    private let urls = Mutex<[URL]>([])

    var opened: [URL] { urls.withLock { $0 } }

    func open(_ url: URL) -> Bool {
        urls.withLock { $0.append(url) }
        return true
    }
}

/// Launches nothing; the test can end a forward's ssh.
final class InertForwardLauncher: ForwardLaunching {
    final class Running: ForwardProcess {
        let onExit: @Sendable (String?) -> Void
        let terminations = Mutex(0)

        init(onExit: @escaping @Sendable (String?) -> Void) { self.onExit = onExit }

        func terminate() { terminations.withLock { $0 += 1 } }
    }

    private let launches = Mutex<[Running]>([])
    var launched: [Running] { launches.withLock { $0 } }

    func launch(executable: URL, arguments: [String], onExit: @escaping @Sendable (String?) -> Void) throws -> any ForwardProcess {
        let running = Running(onExit: onExit)
        launches.withLock { $0.append(running) }
        return running
    }
}

/// Every port is free and accepts at once, except `taken`.
struct OpenLoopback: LocalPortProbing {
    var taken: Set<Int> = []
    var accepting = true

    func isFree(_ port: Int) -> Bool { !taken.contains(port) }
    func accepts(_ port: Int) -> Bool { accepting }
}

enum PortFixtures {
    static let vite = SessionPort(sessionId: "s-7f3a", port: 5173, processName: "node", address: .loopbackV6)
    static let astro = SessionPort(sessionId: "s-7f3a", port: 4321, processName: "node", address: .loopbackV4)
    static let django = SessionPort(sessionId: "s-21c9", port: 8000, processName: "python3.12", address: .any)
    static let studio = HostAddress("me@studio.local")!
}

@MainActor
struct PortsModelTests {
    let sent = SentMessages()
    let opener = RecordingOpener()

    func makeModel(forwarder: PortForwarder? = nil) -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now }, ports: PortsModel(opener: opener))
        model.onSend = { sent.record($0) }
        model.ports.use(forwarder)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        return model
    }

    @Test func watchesFollowTheViewsAndAreCounted() {
        let model = makeModel()
        model.ports.watch(["s-7f3a"])
        model.ports.watch(["s-7f3a", "s-21c9"])
        #expect(sent.all == [.watchPorts(sessionId: "s-7f3a"), .watchPorts(sessionId: "s-21c9")])
        model.ports.unwatch(["s-7f3a"])
        #expect(sent.all.count == 2)
        model.ports.unwatch(["s-7f3a", "s-21c9"])
        #expect(sent.all.suffix(2) == [.unwatchPorts(sessionId: "s-21c9"), .unwatchPorts(sessionId: "s-7f3a")])
        // An extra unwatch sends nothing.
        model.ports.unwatch(["s-7f3a"])
        #expect(sent.all.count == 4)
    }

    @Test func portsAreKeptOnlyForWatchedSessionsAndValidated() {
        let model = makeModel()
        model.apply(.ports(sessionId: "s-7f3a", ports: [PortFixtures.astro]))
        #expect(model.ports.ports.isEmpty)
        // Only `mc-relay` asks for forward authorizations; an app ignores the answer.
        model.apply(.forwardAuthorized(port: 4321, address: .any))
        #expect(model.ports.ports.isEmpty && model.toast == nil)
        model.ports.watch(["s-7f3a"])
        let foreign = SessionPort(sessionId: "s-other", port: 3000, processName: "x", address: .any)
        let privileged = SessionPort(sessionId: "s-7f3a", port: 80, processName: "x", address: .any)
        model.apply(.ports(sessionId: "s-7f3a", ports: [PortFixtures.vite, foreign, privileged, PortFixtures.astro]))
        #expect(model.ports.ports(for: ["s-7f3a"]) == [PortFixtures.astro, PortFixtures.vite])
        model.ports.unwatch(["s-7f3a"])
        #expect(model.ports.ports.isEmpty)
    }

    @Test func aNewConnectionSendsTheWatchesAgain() {
        let model = makeModel()
        model.ports.watch(["s-7f3a"])
        model.apply(.event(seq: 2, .snapshot(sessions: Fixtures.sessions, pending: [])))
        #expect(sent.all == [.watchPorts(sessionId: "s-7f3a"), .watchPorts(sessionId: "s-7f3a")])
    }

    @Test func anOldHostTurnsPortsOff() {
        let model = makeModel()
        // An unrelated "invalid message" before any watch is not about ports.
        model.apply(.error(PortsModel.oldHostMessage))
        #expect(model.ports.hostSupportsPorts)
        model.ports.watch(["s-7f3a"])
        model.apply(.error(PortsModel.oldHostMessage))
        #expect(!model.ports.hostSupportsPorts)
        model.apply(.event(seq: 2, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.ports.watch(["s-21c9"])
        #expect(sent.all == [.watchPorts(sessionId: "s-7f3a")])
        model.ports.use(nil)
        #expect(model.ports.hostSupportsPorts)
    }

    @Test func onTheStudioOpenGoesStraightToLocalhost() async {
        let model = makeModel()
        #expect(!model.ports.forwardsPorts)
        await model.ports.open(PortFixtures.astro)
        #expect(opener.opened == [URL(string: "http://localhost:4321")!])
        #expect(model.ports.status(of: PortFixtures.astro) == .idle)
        model.ports.stop(PortFixtures.astro)
    }

    @Test func onAClientOpenForwardsThenOpensTheLocalPort() async throws {
        let launcher = InertForwardLauncher()
        let forwarder = PortForwarder(host: PortFixtures.studio, launcher: launcher, probe: OpenLoopback(taken: [4321]))
        let model = makeModel(forwarder: forwarder)
        #expect(model.ports.forwardsPorts)
        await model.ports.open(PortFixtures.astro)
        #expect(opener.opened == [URL(string: "http://localhost:4322")!])
        #expect(model.ports.status(of: PortFixtures.astro) == .forwarded(localPort: 4322))
        // The forwarded session stays watched without a view.
        #expect(sent.all == [.watchPorts(sessionId: "s-7f3a")])
        model.ports.stop(PortFixtures.astro)
        #expect(model.ports.status(of: PortFixtures.astro) == .idle)
        #expect(sent.all.last == .unwatchPorts(sessionId: "s-7f3a"))
        #expect(launcher.launched[0].terminations.withLock { $0 } == 1)
    }

    @Test func aPortIsOpeningUntilItsForwardWorks() async throws {
        // The forward never becomes ready, and is not given up on while the test looks: with
        // the default few seconds, a busy run reported "didn't start in time" first.
        let forwarder = PortForwarder(
            host: PortFixtures.studio, launcher: InertForwardLauncher(), probe: OpenLoopback(accepting: false),
            readyTimeout: .seconds(3_600))
        let model = makeModel(forwarder: forwarder)
        let opening = Task { await model.ports.open(PortFixtures.astro) }
        #expect(await eventually { model.ports.status(of: PortFixtures.astro) == .opening })
        forwarder.stopAll()
        await opening.value
        #expect(model.ports.status(of: PortFixtures.astro) == .idle)
        #expect(model.ports.problem == nil)
    }

    @Test func aFailedOpenIsExplained() async throws {
        let forwarder = PortForwarder(
            host: PortFixtures.studio, launcher: InertForwardLauncher(), probe: OpenLoopback(accepting: false),
            readyTimeout: .milliseconds(30))
        let model = makeModel(forwarder: forwarder)
        await model.ports.open(PortFixtures.astro)
        #expect(model.ports.problem == "The forward didn’t start in time.")
        #expect(opener.opened.isEmpty)
        #expect(model.ports.status(of: PortFixtures.astro) == .idle)
    }

    @Test func forwardsStopWhenTheirPortOrSessionGoesAway() async throws {
        let launcher = InertForwardLauncher()
        let forwarder = PortForwarder(host: PortFixtures.studio, launcher: launcher, probe: OpenLoopback())
        let model = makeModel(forwarder: forwarder)
        model.ports.watch(["s-7f3a", "s-21c9"])
        await model.ports.open(PortFixtures.astro)
        await model.ports.open(PortFixtures.vite)
        await model.ports.open(PortFixtures.django)
        #expect(model.ports.forwards.count == 3)
        // 5173 is gone from s-7f3a.
        model.apply(.ports(sessionId: "s-7f3a", ports: [PortFixtures.astro]))
        #expect(Set(model.ports.forwards.keys.map(\.remotePort)) == [4321, 8000])
        // s-21c9 ended.
        model.apply(.event(seq: 3, .sessionRemoved(id: "s-21c9")))
        #expect(Set(model.ports.forwards.keys.map(\.remotePort)) == [4321])
        // A snapshot without s-7f3a (it ended while disconnected).
        model.apply(.event(seq: 4, .snapshot(sessions: [], pending: [])))
        #expect(model.ports.forwards.isEmpty)
        #expect(launcher.launched.map { $0.terminations.withLock { $0 } } == [1, 1, 1])
    }

    @Test func sshEndingIsNoticed() async throws {
        let launcher = InertForwardLauncher()
        let forwarder = PortForwarder(host: PortFixtures.studio, launcher: launcher, probe: OpenLoopback())
        let model = makeModel(forwarder: forwarder)
        await model.ports.open(PortFixtures.astro)
        launcher.launched[0].onExit("Connection closed")
        #expect(await eventually { model.ports.forwards.isEmpty })
    }

    @Test func quittingOrChangingRoleStopsEveryForward() async throws {
        let launcher = InertForwardLauncher()
        let forwarder = PortForwarder(host: PortFixtures.studio, launcher: launcher, probe: OpenLoopback())
        let model = makeModel(forwarder: forwarder)
        await model.ports.open(PortFixtures.astro)
        model.ports.stopAll()
        #expect(model.ports.forwards.isEmpty)
        await model.ports.open(PortFixtures.django)
        model.ports.use(nil)
        #expect(launcher.launched.map { $0.terminations.withLock { $0 } } == [1, 1])
    }

    @Test func aClientForwardsAndTheStudioDoesNot() throws {
        let config = try #require(ClientConfig(host: "me@studio.local", socketPath: "/Users/me/control.sock"))
        // The way each Open travels is picked then (`AutoPortForwarder`).
        #expect(PortsModel.forwarder(role: .client, client: config, identity: nil) is AutoPortForwarder)
        #expect(PortsModel.forwarder(role: .client, client: nil, identity: nil) == nil)
        #expect(PortsModel.forwarder(role: .both, client: config, identity: nil) == nil)
        #expect(PortsModel.forwarder(role: .host, client: nil, identity: nil) == nil)
    }

    @Test func errorsReadPlainly() {
        #expect(PortsModel.describe(.invalidPort(80)) == "Port 80 can’t be forwarded.")
        #expect(PortsModel.describe(.tooManyForwards) == "At most 8 ports can be forwarded at once — stop one first.")
        #expect(PortsModel.describe(.noFreePort) == "No free port on this Mac to forward to.")
        #expect(PortsModel.describe(.busy) == "That port is already opening.")
        #expect(PortsModel.describe(.stopped) == nil)
        #expect(PortsModel.describe(.launchFailed("x")) == "Couldn’t start ssh: x")
        #expect(PortsModel.describe(.exited("bind failed")) == "The forward ended: bind failed")
        #expect(PortsModel.describe(.exited(nil)) == "The forward ended.")
        #expect(PortsModel.describe(.notReady) == "The forward didn’t start in time.")
        #expect(PortsModel.describe(.identityUnavailable) == "The app’s SSH key isn’t set up — finish Settings › Security first.")
        #expect(PortsModel.url(port: 4321) == URL(string: "http://localhost:4321"))
    }

    @Test func theDefaultOpenerIsTheWorkspace() {
        _ = PortsModel()
        _ = AppModel()
    }

    @Test func viewActions() async {
        let model = makeModel()
        let button = PortsButton(ports: model.ports, sessionIds: ["s-7f3a"])
        button.startWatching()
        #expect(sent.all == [.watchPorts(sessionId: "s-7f3a")])
        button.togglePorts()
        #expect(button.popover().sessionIds == ["s-7f3a"])
        model.apply(.ports(sessionId: "s-7f3a", ports: [PortFixtures.astro]))
        let row = PortRow(ports: model.ports, port: PortFixtures.astro, status: .idle)
        row.open()
        #expect(await eventually { opener.opened.count == 1 })
        row.stop()
        button.stopWatching()
        #expect(sent.all.last == .unwatchPorts(sessionId: "s-7f3a"))
        #expect(PortsButton.title(count: 0) == "Ports")
        #expect(PortsButton.title(count: 2) == "Ports · 2")
    }
}
