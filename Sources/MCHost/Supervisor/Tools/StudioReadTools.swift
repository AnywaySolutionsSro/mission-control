import Foundation
import MCProtocol

/// Read tools over the Studio itself: `studio_health` (CPU, memory, disk, thermal state and
/// the busiest sessions) and `session_ports` (what sessions' processes listen on). Chat runs
/// only (the Thread and the supervisor panel). Each call takes one fresh health sample or one
/// port scan through `SupervisorAppAccess`, so each costs a process (`.subprocess`).
///
/// Every line is made by the host. A session is named by its title as the run lists it, and
/// only sessions of `ToolContext.readableSessions` appear: a project's thread sees its own
/// project's sessions. A process name is whatever a program called itself: it is cleaned to
/// one line, quoted (`SessionReadTools.quoted`) and withheld when it looks like it holds a
/// credential (`SessionReadTools.touchesSecrets`). The agent fences the whole answer.
enum StudioReadTools {
    static let studioHealth = "studio_health"
    static let sessionPorts = "session_ports"

    /// Sessions `studio_health` lists at most, and ports `session_ports` lists at most.
    static let maxSessions = 20, maxPorts = 60
    /// Bytes of a `studio_health` answer, and of a `session_ports` answer.
    static let maxHealthBytes = 3 << 10, maxPortsBytes = 12 << 10
    /// Bytes kept of a session's name and of a process name.
    static let maxNameBytes = 80

    static let healthUnavailable = ToolRefusal("health is not available on this host")
    static let portsUnavailable = ToolRefusal("ports are not available on this host")

    static let group = SupervisorToolGroup(
        name: "studio", tools: all,
        guidance: "Use \(studioHealth) when the user asks whether the Studio is busy, hot or short of memory or disk, and "
            + "\(sessionPorts) to see what a session serves.")

    static let all: [SupervisorTool] = [
        tool(studioHealth, "The Studio now: CPU, memory and its pressure, free disk, thermal state, and the busiest sessions.") {
            _, context in
            let sessions = context.readableSessions
            guard let health = await context.app.health(sessions.map(\.id)) else { return .failure(healthUnavailable) }
            return .success(describe(health, sessions: sessions))
        },
        tool(
            sessionPorts, "TCP ports a session's processes listen on: port, process name, address. Without sessionId, every session's.",
            ["sessionId": SupervisorTool.string("A session id from list_sessions")]
        ) { input, context in
            var sessions = context.readableSessions
            if input["sessionId"] != nil {
                guard let session = AppReadTools.session(input, context) else { return .failure(AppReadTools.unknownSession) }
                sessions = [session]
            }
            guard let scan = await context.app.ports(sessions.map(\.id)) else { return .failure(portsUnavailable) }
            return .success(describe(ports: scan.ports, sessions: sessions, skipped: scan.skipped))
        },
    ]

    private static func tool(
        _ name: String, _ description: String, _ properties: [String: JSONValue] = [:],
        _ run: @escaping @Sendable (JSONValue, ToolContext) async -> Result<String, ToolRefusal>
    ) -> SupervisorTool {
        SupervisorTool(
            name: name, description: description, inputSchema: SupervisorTool.schema(properties), kinds: [.chat],
            needsProject: false, cost: .subprocess, handler: .read(run))
    }

    // MARK: - Health

    /// `cpu 41% · memory 48 of 64 GB (pressure: warning) · disk 120 GB free · thermal: fair`,
    /// then `sessions by load:` and one line per session of `sessions` with processes, the
    /// busiest first, at most `maxSessions`: `"Login fix" · cpu 180% · 2.1 GB`. A reading the
    /// sample lacks says `unknown`. Memory is in binary gigabytes (as Activity Monitor shows
    /// it), the disk in decimal ones (as Finder shows it). At most `maxHealthBytes`.
    static func describe(_ health: StudioHealth, sessions: [SessionInfo]) -> String {
        let cpu = health.cpuPercent.map { String(format: "cpu %.0f%%", $0) } ?? "cpu unknown"
        var memory = "memory unknown"
        if let used = health.memoryUsedBytes, let total = health.memoryTotalBytes {
            memory = String(format: "memory %.0f of %.0f GB", Double(used) / gib, Double(total) / gib)
        }
        let disk = health.diskFreeBytes.map { String(format: "disk %.0f GB free", Double($0) / 1e9) } ?? "disk unknown"
        let first = [cpu, memory + " (pressure: \(health.memoryPressure.rawValue))", disk, "thermal: " + health.thermal.rawValue]
        let names = Dictionary(sessions.map { ($0.id, $0.displayName) }, uniquingKeysWith: { first, _ in first })
        let loads = health.sessions.compactMap { load in names[load.sessionId].map { (name: $0, load: load) } }.prefix(maxSessions)
        let lines = loads.map { entry in
            [quoted(entry.name), String(format: "cpu %.0f%%", entry.load.cpuPercent), size(entry.load.rssBytes)].joined(separator: " · ")
        }
        let tail = lines.isEmpty ? ["sessions by load: none"] : ["sessions by load:"] + lines
        return SupervisorText.bounded(([first.joined(separator: " · ")] + tail).joined(separator: "\n"), maxBytes: maxHealthBytes)
    }

    private static let gib = 1_073_741_824.0

    /// `2.1 GB` from one binary gigabyte up, else `256 MB`.
    private static func size(_ bytes: UInt64) -> String {
        let value = Double(bytes)
        return value >= gib ? String(format: "%.1f GB", value / gib) : String(format: "%.0f MB", value / 1_048_576)
    }

    // MARK: - Ports

    /// One line per port of a session in `sessions`, in their order, then by port:
    /// `"Login fix" · 3000 · "node" · 127.0.0.1` (the address is `127.0.0.1`, `::1` or `*`
    /// for every address). Ports of other sessions are left out. At most `maxPorts`, then a
    /// line counting the rest. A first line says how many sessions the scan left out
    /// (`skipped`). At most `maxPortsBytes`.
    static func describe(ports: [SessionPort], sessions: [SessionInfo], skipped: Int = 0) -> String {
        let order = Dictionary(sessions.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        let shown = ports.compactMap { port in order[port.sessionId].map { (index: $0, port: port) } }
            .sorted { ($0.index, $0.port.port) < ($1.index, $1.port.port) }
        let cut = skipped > 0 ? ["… the scan was cut: sessions not scanned (too many processes): \(skipped)"] : []
        guard !shown.isEmpty else { return (cut + ["(no listening ports)"]).joined(separator: "\n") }
        let lines = shown.prefix(maxPorts).map { entry in
            let port = entry.port
            let process = SessionReadTools.touchesSecrets(port.processName) ? SessionReadTools.withheld : quoted(port.processName)
            return [quoted(sessions[entry.index].displayName), String(port.port), process, port.address.rawValue]
                .joined(separator: " · ")
        }
        let rest = shown.count - lines.count
        return SupervisorText.bounded(
            (cut + lines + (rest > 0 ? ["… \(rest) more left out"] : [])).joined(separator: "\n"), maxBytes: maxPortsBytes)
    }

    private static func quoted(_ text: String) -> String {
        SessionReadTools.quoted(text, maxBytes: maxNameBytes)
    }
}
