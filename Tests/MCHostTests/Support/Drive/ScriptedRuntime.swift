import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// What a scripted runtime made: every launch spec, transport spec and transport, in order.
final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var launches: [AgentLaunchSpec] = []
    private var spawns: [TransportSpec] = []
    private var made: [ScriptedTransport] = []

    /// Every `AgentLaunchSpec` the engine asked a session for.
    var specs: [AgentLaunchSpec] { lock.withLock { launches } }
    /// Every `TransportSpec` a driver spawned.
    var transportSpecs: [TransportSpec] { lock.withLock { spawns } }
    var transports: [ScriptedTransport] { lock.withLock { made } }
    /// The latest transport.
    var transport: ScriptedTransport? { transports.last }
    /// `stop` calls across every transport.
    var stops: Int { transports.reduce(0) { $0 + $1.stopCalls } }

    fileprivate func record(_ launch: AgentLaunchSpec) {
        lock.withLock { launches.append(launch) }
    }

    fileprivate func record(_ spec: TransportSpec, _ transport: ScriptedTransport) {
        lock.withLock {
            spawns.append(spec)
            made.append(transport)
        }
    }
}

/// An `AgentRuntime` whose transports replay scripts. Every spec passes `HomeGuard` first.
enum ScriptedRuntime {
    typealias MakeTransport = @Sendable (TransportSpec) -> any AgentTransport
    /// Builds a driver over the transport factory it is given (`ClaudeSession`, `CodexSession`).
    typealias Driver = @Sendable (AgentLaunchSpec, _ makeTransport: @escaping MakeTransport) -> (any AgentSession)?

    /// `scripts` is keyed by the executable's file name (`claude`, `codex`); each spawn gets
    /// a fresh replay of its script. `drivers` builds sessions; an agent without one gets nil.
    /// A spawn that reaches the real home is reported at the caller's location.
    static func runtime(
        scripts: [String: AgentScript], clock: @escaping @Sendable () -> Date, drivers: [AgentKind: Driver] = [:],
        file: StaticString = #filePath, line: UInt = #line, fileID: StaticString = #fileID
    ) -> (AgentRuntime, Recorder) {
        let recorder = Recorder()
        let makeTransport: MakeTransport = { spec in
            HomeGuard.assertIsolated(spec, file: file, line: line, fileID: fileID)
            let name = spec.executable.lastPathComponent
            let script = scripts[name] ?? missing(name)
            let transport = ScriptedTransport(script)
            recorder.record(spec, transport)
            return transport
        }
        let runtime = AgentRuntime(
            makeTransport: makeTransport,
            makeSession: { launch, makeTransport in
                HomeGuard.assertIsolated(launch, file: file, line: line, fileID: fileID)
                recorder.record(launch)
                return drivers[launch.agent]?(launch, makeTransport)
            },
            clock: clock)
        return (runtime, recorder)
    }

    /// A spawn nobody scripted: a test issue, and a process that ends at once.
    private static func missing(_ name: String) -> AgentScript {
        Issue.record("no agentscript for executable \(name)")
        return AgentScript(steps: [.exit(127, stderr: "no script")])
    }
}
