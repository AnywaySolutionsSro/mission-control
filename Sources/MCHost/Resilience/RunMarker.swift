import Darwin
import Foundation

/// What happened to the previous run of the host, as `RunMarker` reads it at start.
public enum RestartCause: String, Sendable, Equatable {
    /// The last run quit cleanly on this boot, or there was no earlier run: sessions missing
    /// from tmux ended on their own.
    case clean
    /// The last run never quit cleanly, on this boot: the host (or the app) crashed.
    case hostCrash
    /// The Mac restarted (or lost power) since the last run: tmux and every agent went with it.
    case reboot
}

/// A small file in the host folder recording whether the host is running, and since which
/// boot. A clean quit marks it clean; a crash or a power cut leaves it "running".
public struct RunMarker: Sendable {
    struct State: Codable, Equatable {
        var running: Bool
        /// `kern.boottime`, seconds since 1970; nil when it could not be read.
        var bootTime: Double?
    }

    static let maxBytes = 1_024
    /// Boot times are compared with this much slack (the kernel adjusts them slightly).
    static let bootSlack: TimeInterval = 5

    let url: URL
    let bootTime: @Sendable () -> Date?

    public init(url: URL, bootTime: @escaping @Sendable () -> Date? = { RunMarker.kernelBootTime() }) {
        self.url = url
        self.bootTime = bootTime
    }

    /// How the previous run ended. No marker is a first run (clean); an unreadable one is
    /// treated as a crash, which only ever offers recovery.
    public func previousCause() -> RestartCause {
        let data: Data?
        do {
            data = try HostPaths.existingFile(url.path)?.data
        } catch {
            return .hostCrash
        }
        guard let data else { return .clean }
        guard data.count <= Self.maxBytes, let state = try? JSONDecoder().decode(State.self, from: data) else {
            return .hostCrash
        }
        return Self.cause(previous: state, currentBoot: bootTime()?.timeIntervalSince1970)
    }

    static func cause(previous: State, currentBoot: Double?) -> RestartCause {
        if let before = previous.bootTime, let now = currentBoot, abs(now - before) > bootSlack {
            return .reboot
        }
        return previous.running ? .hostCrash : .clean
    }

    /// Records that the host runs, on this boot.
    public func markRunning() throws {
        try write(State(running: true, bootTime: bootTime()?.timeIntervalSince1970))
    }

    /// Records a clean quit.
    public func markClean() throws {
        try write(State(running: false, bootTime: bootTime()?.timeIntervalSince1970))
    }

    private func write(_ state: State) throws {
        try HostPaths.replaceAtomically(try JSONEncoder().encode(state), at: url.path, mode: 0o600)
    }

    /// When this Mac booted, from `sysctl`; nil when it cannot be read.
    public static func kernelBootTime(name: String = "kern.boottime") -> Date? {
        var value = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return Date(timeIntervalSince1970: Double(value.tv_sec) + Double(value.tv_usec) / 1_000_000)
    }
}

extension HostPaths {
    /// The host's run marker (`RunMarker`).
    public var runMarker: URL { root.appendingPathComponent("run-state.json") }
    /// The host's resilience settings (`ResilienceConfig`).
    public var resilienceConfig: URL { root.appendingPathComponent("resilience.json") }
}
