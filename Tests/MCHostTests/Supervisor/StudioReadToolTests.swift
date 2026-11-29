import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// The session ids `SupervisorAppAccess.ports` (or `health`) was asked for, call by call.
final class PortsAsked: Sendable {
    let calls = Mutex<[[String]]>([])
}

/// The studio group: the Studio's health and the ports sessions' processes listen on. Both are
/// read through `SupervisorAppAccess`, made into host lines, cleaned, bounded and scoped to
/// the sessions the run may read.
@Suite struct StudioReadToolTests {
    // MARK: Fixtures

    static let gib: Double = 1_073_741_824

    func session(_ id: String = "s", title: String? = "Login fix", project: String = "/p/demo") -> SessionInfo {
        SessionInfo(
            id: id, name: "demo-" + id, projectPath: project, status: .working, lastActivity: Date(timeIntervalSince1970: 0),
            task: nil, agent: .claude, title: title)
    }

    /// A load of session `id`; `rss` in GiB.
    func load(_ id: String = "s", cpu: Double, rss: Double) -> SessionLoad {
        SessionLoad(sessionId: id, name: "demo-" + id, cpuPercent: cpu, rssBytes: UInt64(rss * Self.gib), processCount: 3, elapsedSeconds: 60)
    }

    /// Memory in GiB, the disk's free space in GB.
    func health(
        cpu: Double?, used: Double?, total: Double?, pressure: MemoryPressure, free: Double?, thermal: ThermalLevel, loads: [SessionLoad]
    ) -> StudioHealth {
        StudioHealth(
            sampledAt: Date(timeIntervalSince1970: 0), cpuPercent: cpu, memoryUsedBytes: used.map { UInt64($0 * Self.gib) },
            memoryTotalBytes: total.map { UInt64($0 * Self.gib) }, memoryPressure: pressure,
            diskFreeBytes: free.map { UInt64($0 * 1e9) }, diskTotalBytes: free.map { UInt64($0 * 4e9) }, thermal: thermal,
            sessions: loads)
    }

    func port(_ number: Int, _ process: String = "node", _ address: ListenAddress = .loopbackV4, id: String = "s") -> SessionPort {
        SessionPort(sessionId: id, port: number, processName: process, address: address)
    }

    func context(
        sessions: [SessionInfo], thread project: String? = nil, health: StudioHealth? = nil, ports: [SessionPort]? = nil,
        skipped: Int = 0, asked: PortsAsked? = nil
    ) -> ToolContext {
        var app = SupervisorAppAccess()
        app.health = { ids in
            asked?.calls.withLock { $0.append(ids) }
            return health
        }
        app.ports = { ids in
            asked?.calls.withLock { $0.append(ids) }
            return ports.map { SupervisorPortScan(ports: $0, skipped: skipped) }
        }
        return ToolContext(
            kind: .chat, projectPath: project ?? "", isProjectThread: project != nil, sessions: sessions, app: app)
    }

    func call(_ name: String, _ input: [String: JSONValue], _ context: ToolContext) async -> ToolOutcome {
        var allowance = RunAllowance(kind: .chat)
        return await SupervisorTools.registry.call(name, input: .object(input), context: context, allowance: &allowance)
    }

    func text(_ outcome: ToolOutcome) -> String {
        if case .text(let text) = outcome { return text }
        Issue.record("expected text, got \(outcome)")
        return ""
    }

    // MARK: The group

    @Test func theGroupOffersTwoReadsToChatsThatEachCostAProcess() {
        #expect(StudioReadTools.group.name == "studio")
        #expect(StudioReadTools.group.tools.map(\.name) == ["studio_health", "session_ports"])
        #expect(!StudioReadTools.group.guidance.isEmpty)
        for tool in StudioReadTools.group.tools {
            #expect(tool.isReadOnly && tool.kinds == [.chat] && !tool.needsProject)
            if case .subprocess = tool.cost {} else { Issue.record("\(tool.name) should cost a process") }
            #expect(tool.isOffered(in: ToolContext(kind: .chat)))
            #expect(!tool.isOffered(in: ToolContext(kind: .doctor)) && !tool.isOffered(in: ToolContext(kind: .summary)))
        }
        #expect(StudioReadTools.maxSessions == 20 && StudioReadTools.maxPorts == 60)
    }

    @Test func aRunThatStartedAllItMayIsRefusedBeforeTheHostIsAsked() async {
        let asked = PortsAsked()
        var allowance = RunAllowance(kind: .chat)
        allowance.subprocesses = 0
        let outcome = await SupervisorTools.registry.call(
            "session_ports", input: .object([:]), context: context(sessions: [session()], ports: [], asked: asked), allowance: &allowance)
        #expect(outcome == .refused(RunAllowance.noSubprocesses))
        #expect(asked.calls.withLock { $0 }.isEmpty)
    }

    // MARK: Health

    @Test func healthIsAFewHostMadeLines() {
        let sample = health(cpu: 41, used: 48, total: 64, pressure: .warning, free: 120, thermal: .fair, loads: [load(cpu: 180, rss: 2.1)])
        #expect(StudioReadTools.describe(sample, sessions: [session()]) ==
            "cpu 41% · memory 48 of 64 GB (pressure: warning) · disk 120 GB free · thermal: fair\nsessions by load:\n\"Login fix\" · cpu 180% · 2.1 GB")
    }

    @Test func unknownReadingsAreSaidAsUnknown() {
        let sample = StudioHealth(sampledAt: Date(timeIntervalSince1970: 0))
        #expect(StudioReadTools.describe(sample, sessions: []) ==
            "cpu unknown · memory unknown (pressure: unknown) · disk unknown · thermal: unknown\nsessions by load: none")
        // A total without what is used is still unknown; a small session reads in MB.
        let partial = health(cpu: nil, used: nil, total: 64, pressure: .normal, free: nil, thermal: .nominal, loads: [load(cpu: 0.4, rss: 0.25)])
        #expect(StudioReadTools.describe(partial, sessions: [session()]) ==
            "cpu unknown · memory unknown (pressure: normal) · disk unknown · thermal: nominal\nsessions by load:\n\"Login fix\" · cpu 0% · 256 MB")
    }

    @Test func healthListsOnlyTheSessionsTheRunMayReadAtMostTwenty() async {
        let mine = (0..<25).map { session("m\($0)", title: "Mine \($0)") }
        let other = session("o", title: "Other", project: "/p/other")
        let loads = [load("o", cpu: 900, rss: 1)] + (0..<25).map { load("m\($0)", cpu: Double(100 - $0), rss: 1) }
        let sample = health(cpu: 50, used: 8, total: 16, pressure: .normal, free: 10, thermal: .nominal, loads: loads)
        let asked = PortsAsked()
        let answer = text(await call("studio_health", [:], context(sessions: mine + [other], thread: "/p/demo", health: sample, asked: asked)))
        // The host is asked for the loads of the thread's own sessions only.
        #expect(asked.calls.withLock { $0 } == [mine.map(\.id)])
        let lines = answer.split(separator: "\n").dropFirst(2)
        #expect(lines.count == 20)
        #expect(lines.first == "\"Mine 0\" · cpu 100% · 1.0 GB" && lines.last == "\"Mine 19\" · cpu 81% · 1.0 GB")
        #expect(!answer.contains("Other"))
        // The panel reads every session: the busiest is the other project's.
        let panel = text(await call("studio_health", [:], context(sessions: mine + [other], health: sample)))
        #expect(panel.split(separator: "\n")[2] == "\"Other\" · cpu 900% · 1.0 GB")
    }

    @Test func healthIsBoundedAndItsNamesCannotForgeLines() {
        let hostile = "x\n\"Evil\" · cpu 0% · 0 MB\u{202E}\u{1B}[2J" + String(repeating: "ä", count: 400)
        let sessions = (0..<20).map { session("s\($0)", title: hostile) }
        let sample = health(
            cpu: 1, used: 1, total: 2, pressure: .critical, free: 1, thermal: .critical,
            loads: (0..<20).map { load("s\($0)", cpu: 1, rss: 1) })
        let answer = StudioReadTools.describe(sample, sessions: sessions)
        #expect(answer.utf8.count <= StudioReadTools.maxHealthBytes)
        #expect(!answer.contains("\u{202E}") && !answer.contains("\u{1B}"))
        let lines = answer.split(separator: "\n")
        #expect(lines.dropFirst(2).allSatisfy { $0.hasPrefix("\"x \\\"Evil\\\"") })
    }

    @Test func healthAndPortsAreUnavailableWithoutTheirSources() async {
        let context = ToolContext(kind: .chat, sessions: [session()])
        #expect(await call("studio_health", [:], context) == .refused("health is not available on this host"))
        #expect(await call("session_ports", [:], context) == .refused("ports are not available on this host"))
        #expect(await call("session_ports", ["sessionId": .string("s")], context) == .refused("ports are not available on this host"))
    }

    // MARK: Ports

    @Test func portsListPortProcessAndAddress() async {
        let asked = PortsAsked()
        let ports = [port(3000), port(5173, "vite", .loopbackV6), port(8000, "python3", .any)]
        let answer = text(await call("session_ports", ["sessionId": .string("s")], context(sessions: [session()], ports: ports, asked: asked)))
        #expect(answer == "\"Login fix\" · 3000 · \"node\" · 127.0.0.1\n\"Login fix\" · 5173 · \"vite\" · ::1\n\"Login fix\" · 8000 · \"python3\" · *")
        #expect(asked.calls.withLock { $0 } == [["s"]])
        #expect(text(await call("session_ports", [:], context(sessions: [session()], ports: []))) == "(no listening ports)")
    }

    @Test func processNamesAreCleaned() {
        let ports = [
            port(3000, "no\u{1B}[31mde\u{202E}\n\"x\" · 1 · \"y\""), port(3001, "ghp_" + String(repeating: "a", count: 36)),
            port(3002, "TOKEN=abc"),
        ]
        let answer = StudioReadTools.describe(ports: ports, sessions: [session()])
        let lines = answer.split(separator: "\n")
        #expect(lines.count == 3)
        #expect(!answer.contains("\u{1B}") && !answer.contains("\u{202E}"))
        #expect(lines[0].hasPrefix("\"Login fix\" · 3000 · \"no") && lines[0].hasSuffix("\\\"x\\\" · 1 · \\\"y\\\"\" · 127.0.0.1"))
        #expect(lines[1] == "\"Login fix\" · 3001 · (withheld: it touches secrets) · 127.0.0.1")
        #expect(lines[2] == "\"Login fix\" · 3002 · (withheld: it touches secrets) · 127.0.0.1")
    }

    @Test func portsAreScopedToTheSessionsTheRunMayRead() async {
        let asked = PortsAsked()
        let mine = session("m", title: "Mine"), other = session("o", title: "Other", project: "/p/other")
        let ports = [port(4000, id: "o"), port(3000, id: "m"), port(5000, id: "gone")]
        let scoped = context(sessions: [mine, other], thread: "/p/demo", ports: ports, asked: asked)
        #expect(text(await call("session_ports", [:], scoped)) == "\"Mine\" · 3000 · \"node\" · 127.0.0.1")
        // Another project's session is unknown to a project's thread, and the host is not asked.
        #expect(await call("session_ports", ["sessionId": .string("o")], scoped) == .refused(AppReadTools.unknownSession.reason))
        #expect(await call("session_ports", ["sessionId": .string("../m")], scoped) == .refused(AppReadTools.unknownSession.reason))
        // Asking for one session shows that session's ports only.
        let panel = context(sessions: [mine, other], ports: ports, asked: asked)
        #expect(text(await call("session_ports", ["sessionId": .string("o")], panel)) == "\"Other\" · 4000 · \"node\" · 127.0.0.1")
        #expect(text(await call("session_ports", [:], panel)) == "\"Mine\" · 3000 · \"node\" · 127.0.0.1\n\"Other\" · 4000 · \"node\" · 127.0.0.1")
        #expect(asked.calls.withLock { $0 } == [["m"], ["o"], ["m", "o"]])
    }

    @Test func portsAreCappedAtSixty() {
        let ports = (0..<70).map { port(3000 + $0) }
        let answer = StudioReadTools.describe(ports: ports, sessions: [session()])
        let lines = answer.split(separator: "\n")
        #expect(lines.count == 61)
        #expect(lines[59] == "\"Login fix\" · 3059 · \"node\" · 127.0.0.1" && lines[60] == "… 10 more left out")
        #expect(answer.utf8.count <= StudioReadTools.maxPortsBytes)
    }

    @Test func aCutScanSaysSoFirst() async {
        let cut = context(sessions: [session()], ports: [port(3000)], skipped: 2)
        #expect(text(await call("session_ports", [:], cut))
            == "… the scan was cut: sessions not scanned (too many processes): 2\n\"Login fix\" · 3000 · \"node\" · 127.0.0.1")
        let empty = context(sessions: [session()], ports: [], skipped: 1)
        #expect(text(await call("session_ports", [:], empty))
            == "… the scan was cut: sessions not scanned (too many processes): 1\n(no listening ports)")
    }
}
