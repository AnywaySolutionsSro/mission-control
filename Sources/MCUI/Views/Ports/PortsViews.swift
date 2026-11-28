import MCClient
import MCProtocol
import SwiftUI

/// The Ports chip for a session header or a project page: how many ports the sessions
/// listen on; clicking it opens `PortsPopover`. Its sessions are watched while it is shown.
struct PortsButton: View {
    let ports: PortsModel
    let sessionIds: [String]
    @State private var isShowingPorts = false

    var body: some View {
        let count = ports.ports(for: sessionIds).count
        Button(action: togglePorts) {
            PillLabel(title: Self.title(count: count), symbol: "network", key: nil)
        }
        .buttonStyle(PillStyle(kind: .outline))
        .help("Dev servers these sessions listen on")
        .popover(isPresented: $isShowingPorts, arrowEdge: .bottom, content: popover)
        .onAppear(perform: startWatching)
        .onDisappear(perform: stopWatching)
    }

    static func title(count: Int) -> String {
        count == 0 ? "Ports" : "Ports · \(count)"
    }

    func togglePorts() {
        isShowingPorts.toggle()
    }

    func popover() -> PortsPopover {
        PortsPopover(ports: ports, sessionIds: sessionIds)
    }

    func startWatching() {
        ports.watch(sessionIds)
    }

    func stopWatching() {
        ports.unwatch(sessionIds)
    }
}

/// The detected ports of some sessions: each with its process, Open, and (when forwarded)
/// the local port and Stop.
struct PortsPopover: View {
    static let width: CGFloat = 460

    let ports: PortsModel
    let sessionIds: [String]

    var body: some View {
        let list = ports.ports(for: sessionIds)
        VStack(alignment: .leading, spacing: Metrics.md) {
            SectionLabel(title: "Ports")
            if !ports.hostSupportsPorts {
                note("Update AI Mission Control on the Studio to see its ports.")
            } else if list.isEmpty {
                note("No dev servers are listening in this session yet.")
            } else {
                VStack(spacing: Metrics.xs) {
                    ForEach(list) { port in
                        PortRow(ports: ports, port: port, status: ports.status(of: port))
                    }
                }
            }
            if let problem = ports.problem {
                Text(verbatim: problem)
                    .font(Typography.small)
                    .foregroundStyle(Palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if ports.forwardsPorts {
                note("Forwarded over ssh to this Mac only (127.0.0.1).")
            }
        }
        .padding(Metrics.lg)
        .frame(width: Self.width, alignment: .leading)
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .font(Typography.small)
            .foregroundStyle(Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// One port: `:4321 node`, its state, and its actions.
struct PortRow: View {
    let ports: PortsModel
    let port: SessionPort
    let status: PortsModel.Status

    var body: some View {
        HStack(spacing: Metrics.sm) {
            Text(verbatim: ":" + String(port.port))
                .font(Typography.mono.weight(.semibold))
                .foregroundStyle(Palette.textPrimary)
                .fixedSize()
            Text(verbatim: port.processName)
                .font(Typography.secondary)
                .foregroundStyle(Palette.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: Metrics.sm)
            state
            Button(action: open) {
                PillLabel(title: "Open", symbol: "arrow.up.right.square", key: nil)
            }
            .buttonStyle(PillStyle(kind: .outline))
            .fixedSize()
            .disabled(status == .opening)
            .help("Open http://localhost in the browser")
            if case .forwarded = status {
                Button(action: stop) {
                    PillLabel(title: "Stop", symbol: "stop.circle", key: nil)
                }
                .buttonStyle(PillStyle(kind: .quiet))
                .fixedSize()
                .help("Stop forwarding this port")
            }
        }
        .padding(.horizontal, Metrics.md)
        .padding(.vertical, Metrics.sm)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
    }

    @ViewBuilder private var state: some View {
        switch status {
        case .idle:
            EmptyView()
        case .opening:
            ProgressView().controlSize(.small)
        case .forwarded(let local):
            Text(verbatim: "→ localhost:" + String(local))
                .font(Typography.numeric)
                .foregroundStyle(Palette.success)
                .lineLimit(1)
                .fixedSize()
        }
    }

    func open() {
        ports.requestOpen(port)
    }

    func stop() {
        ports.stop(port)
    }
}
