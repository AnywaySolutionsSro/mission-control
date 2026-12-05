import Foundation
import MCProtocol

/// One listening socket as `lsof` reported it.
struct Listener: Equatable, Sendable {
    let pid: Int32
    let command: String
    /// The `n` field, such as `127.0.0.1:4321`, `[::1]:4321` or `*:4321`.
    let name: String
}

/// Reads `lsof -F pcn` output: a `p<pid>` line, then `c<command>`, then for each socket an
/// `f<fd>` and an `n<name>` line. Unknown field lines are skipped.
enum ListenerParser {
    /// At most this many listeners are read; the rest is ignored.
    static let maxListeners = 1_024

    static func parse(_ output: String) -> [Listener] {
        var listeners: [Listener] = []
        var pid: Int32?
        var command = ""
        for line in output.split(separator: "\n") where listeners.count < maxListeners {
            let value = String(line.dropFirst())
            switch line.first {
            case "p":
                pid = Int32(value)
                command = ""
            case "c":
                command = value
            case "n":
                if let pid { listeners.append(Listener(pid: pid, command: command, name: value)) }
            default:
                continue
            }
        }
        return listeners
    }

    /// The address and port of a listener name, or nil when it is not a loopback or wildcard
    /// listener on a valid port (a connected socket's `a->b` name is never one).
    static func endpoint(_ name: String) -> (address: ListenAddress, port: Int)? {
        guard !name.contains("->"), let colon = name.lastIndex(of: ":"),
              let port = Int(name[name.index(after: colon)...]), (1...65535).contains(port)
        else { return nil }
        var host = String(name[..<colon])
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        guard let address = ListenAddress(rawValue: host) else { return nil }
        return (address, port)
    }
}

/// Turns a session's raw listeners into what the client is told.
enum PortFilter {
    /// A session reports at most this many ports.
    static let maxPorts = 32
    static let unknownName = "unknown"

    /// Only listeners owned by `pids`, on loopback or every address, on a port of
    /// `SessionPort.range`; one entry per port (127.0.0.1 over `*` over ::1, so the
    /// forward targets IPv4 whenever it can), sorted by port.
    static func ports(sessionId: String, listeners: [Listener], pids: Set<Int32>) -> [SessionPort] {
        var best: [Int: SessionPort] = [:]
        for listener in listeners where pids.contains(listener.pid) {
            guard let (address, port) = ListenerParser.endpoint(listener.name), SessionPort.isValid(port: port)
            else { continue }
            let name = TextSanitizer.plain(listener.command, maxLength: SessionPort.maxNameLength)
            let candidate = SessionPort(
                sessionId: sessionId, port: port, processName: name.isEmpty ? unknownName : name, address: address)
            if let current = best[port], rank(current.address) <= rank(address) { continue }
            best[port] = candidate
        }
        return Array(best.values.sorted { $0.port < $1.port }.prefix(maxPorts))
    }

    private static func rank(_ address: ListenAddress) -> Int {
        switch address {
        case .loopbackV4: 0
        case .any: 1
        case .loopbackV6: 2
        }
    }
}
