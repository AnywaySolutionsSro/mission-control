import MCProtocol
import SwiftUI

/// The inspector's Context and usage part: how much of the context window the session uses,
/// its cost estimate, the agent's subscription windows (the Dashboard's meters), and the
/// Context and Usage and limits panels.
struct InspectorUsageSection: View {
    let model: AppModel
    let session: SessionRowModel
    let store: SessionInspectorStore

    var body: some View {
        let context = session.contextUsed
        InspectorSectionView(section: .usage, store: store, count: context.map(Self.percent)) {
            if let context {
                meter(title: "Context", value: Self.percent(context), fraction: context, level: Self.level(context))
                InspectorNote(text: Self.compactNote)
            } else {
                InspectorNote(text: "Context use is not reported yet.")
            }
            if let cost = model.dashboardData.sessionUsage[session.id]?.costUSD {
                InspectorNote(text: Self.costText(cost))
            }
            ForEach(Self.meters(model.dashboard.usage, agent: session.agent)) { meter in
                self.meter(title: meter.title, value: meter.value, fraction: meter.fraction, level: meter.level)
            }
            if !model.isInTerminal(session.id) {
                HStack(spacing: Metrics.md) {
                    InspectorLink(title: SessionPanel.context.title, symbol: SessionPanel.context.symbol, action: openContext)
                    InspectorLink(title: SessionPanel.usage.title, symbol: SessionPanel.usage.symbol, action: openUsage)
                }
            }
        }
    }

    private func meter(title: String, value: String, fraction: Double?, level: UsageLevel) -> some View {
        VStack(alignment: .leading, spacing: Metrics.xxs) {
            HStack(spacing: Metrics.xs) {
                Text(verbatim: title).foregroundStyle(Palette.textSecondary)
                Spacer(minLength: 0)
                Text(verbatim: value).foregroundStyle(level.textColor)
            }
            .font(Typography.small)
            .lineLimit(1)
            if let fraction {
                MeterBar(fraction: fraction, level: level, height: 3)
            }
        }
        .accessibilityElement(children: .combine)
    }

    static let compactNote = "/compact in the composer summarises the conversation to free room."

    /// "14%".
    static func percent(_ fraction: Double) -> String {
        "\(Int((min(1, max(0, fraction)) * 100).rounded()))%"
    }

    static func level(_ fraction: Double) -> UsageLevel {
        .of(fraction * 100, warning: Thresholds.context.warning, critical: Thresholds.context.critical)
    }

    /// "≈ $4.20 so far (list price, not a bill)".
    static func costText(_ cost: Double) -> String {
        "≈ " + DashboardFormat.dollars(cost) + " so far (" + DashboardModel.costNote + ")"
    }

    /// The Dashboard's subscription meters for `agent` (their titles start with its name).
    static func meters(_ meters: [MeterModel], agent: AgentKind) -> [MeterModel] {
        let name = AgentBadge.style(for: agent).label + " "
        return meters.filter { $0.title.hasPrefix(name) }
    }

    func openContext() {
        model.open(.context, sessionId: session.id)
    }

    func openUsage() {
        model.open(.usage, sessionId: session.id)
    }
}

/// The inspector's MCP servers part: each server's state, with Sign in on one that needs it
/// (`McpServerRow`), and the MCP servers panel. Shown while the session lists servers. A
/// server turned off in Octopod gets no Sign in and doesn't count as needing one.
struct InspectorMcpSection: View {
    let model: AppModel
    let session: SessionRowModel
    let store: SessionInspectorStore

    var body: some View {
        let servers = PanelServer.rows(model.catalog(for: session.id)?.mcp ?? [])
        if !servers.isEmpty {
            let off = model.mcpOffNames(session.agent)
            InspectorSectionView(section: .mcp, store: store, count: Self.count(servers.count, needSignIn: Self.needSignIn(servers, off: off))) {
                ForEach(servers) { server in
                    McpServerRow(
                        server: server, signInTitle: model.mcpSignInTitle(for: session.agent), onSignIn: signIn,
                        isOffInOctopod: off.contains(server.name))
                }
                if !model.isInTerminal(session.id) {
                    InspectorLink(title: SessionPanel.mcp.title + "…", symbol: SessionPanel.mcp.symbol, action: openPanel)
                }
            }
        }
    }

    /// "4", or "4 · 2 need sign-in".
    static func count(_ total: Int, needSignIn: Int) -> String {
        needSignIn == 0 ? "\(total)" : "\(total) · \(needSignIn) need sign-in"
    }

    /// The servers waiting for a sign-in that Octopod's sessions use.
    static func needSignIn(_ servers: [PanelServer], off: Set<String>) -> Int {
        servers.filter { $0.state == .needsAuth && !off.contains($0.name) }.count
    }

    /// Opens the session's MCP panel, where the sign-in page shows, and starts the sign-in.
    func signIn(_ server: String) {
        model.signInMcpFromInspector(server: server, sessionId: session.id)
    }

    func openPanel() {
        model.open(.mcp, sessionId: session.id)
    }
}
