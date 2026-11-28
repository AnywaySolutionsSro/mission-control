import AppKit
import MCClient
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// The Ports popover (ports, one forwarded, an error) and its empty and old-host states,
/// plus the chip, in dark and light.
@MainActor
@Suite(.snapshots(record: .missing))
struct PortsSnapshotTests {
    static let popover = CGSize(width: 520, height: 300)
    static let small = CGSize(width: 520, height: 160)

    func model(forwarding: Bool) -> AppModel {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now }, ports: PortsModel(opener: RecordingOpener()))
        let forwarder = forwarding
            ? PortForwarder(host: PortFixtures.studio, launcher: InertForwardLauncher(), probe: OpenLoopback(taken: [4321]))
            : nil
        model.ports.use(forwarder)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.ports.watch(["s-7f3a", "s-21c9"])
        model.apply(.ports(sessionId: "s-7f3a", ports: [PortFixtures.astro, PortFixtures.vite]))
        model.apply(.ports(sessionId: "s-21c9", ports: [PortFixtures.django]))
        return model
    }

    @Test func forwardedPorts() async {
        let model = model(forwarding: true)
        await model.ports.open(PortFixtures.astro)
        let view = PortsPopover(ports: model.ports, sessionIds: ["s-7f3a", "s-21c9"]).background(Palette.surface)
        assertAppearances(of: view, size: Self.popover, named: "ports-forwarded")
    }

    @Test func aFailedForward() async {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now }, ports: PortsModel(opener: RecordingOpener()))
        model.ports.use(PortForwarder(
            host: PortFixtures.studio, launcher: InertForwardLauncher(), probe: OpenLoopback(accepting: false),
            readyTimeout: .milliseconds(10)))
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.ports.watch(["s-7f3a"])
        model.apply(.ports(sessionId: "s-7f3a", ports: [PortFixtures.astro]))
        await model.ports.open(PortFixtures.astro)
        let view = PortsPopover(ports: model.ports, sessionIds: ["s-7f3a"]).background(Palette.surface)
        assertAppearances(of: view, size: Self.small, named: "ports-failed")
    }

    @Test func onTheStudio() {
        let model = model(forwarding: false)
        let view = PortsPopover(ports: model.ports, sessionIds: ["s-7f3a"]).background(Palette.surface)
        assertAppearances(of: view, size: Self.small, named: "ports-local")
    }

    @Test func noPorts() {
        let model = model(forwarding: false)
        let view = PortsPopover(ports: model.ports, sessionIds: ["s-0000"]).background(Palette.surface)
        assertAppearances(of: view, size: Self.small, named: "ports-empty")
    }

    @Test func anOldHost() {
        let model = model(forwarding: false)
        model.apply(.error(PortsModel.oldHostMessage))
        let view = PortsPopover(ports: model.ports, sessionIds: ["s-7f3a"]).background(Palette.surface)
        assertAppearances(of: view, size: Self.small, named: "ports-old-host")
    }

    @Test func theChip() {
        let model = model(forwarding: false)
        let view = Canvas {
            HStack(spacing: Metrics.md) {
                PortsButton(ports: model.ports, sessionIds: ["s-7f3a"])
                PortsButton(ports: model.ports, sessionIds: ["s-0000"])
                PortRow(ports: model.ports, port: PortFixtures.astro, status: .opening).frame(width: 360)
            }
        }
        assertAppearances(of: view, size: CGSize(width: 700, height: 120), named: "ports-chip")
    }
}
