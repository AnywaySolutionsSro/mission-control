import Darwin
import Foundation
import MCProtocol

/// `mc-relay`: the forced command behind the app's SSH key on the Studio.
///
/// sshd runs it for every connection made with that key, whatever the client asked for.
/// It does one of two things and nothing else: bridge the connection to the host's
/// control socket (telling the host first which device this is), or replace itself with
/// `tmux attach` to one named session of the app's own tmux server. It never starts a
/// shell and never runs the client's text.
public enum Relay {
    public static let refusedStatus: Int32 = 77
    public static let failedStatus: Int32 = 1
    /// Where tmux is on a Mac: Homebrew (Apple silicon, Intel), then a system install.
    public static let tmuxCandidates = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]

    /// What the relay takes from the process, so tests can stand in for each piece.
    public struct System {
        public var input: Int32
        public var output: Int32
        public var errorOutput: Int32
        public var isExecutable: (String) -> Bool
        /// Replaces the process (`execv`); returns only when that failed.
        public var exec: (String, [String]) -> Void

        public init(
            input: Int32,
            output: Int32,
            errorOutput: Int32,
            isExecutable: @escaping (String) -> Bool,
            exec: @escaping (String, [String]) -> Void
        ) {
            self.input = input
            self.output = output
            self.errorOutput = errorOutput
            self.isExecutable = isExecutable
            self.exec = exec
        }
    }

    /// `arguments` are the relay's own (from the `authorized_keys` line, without the program
    /// name). `environment` is sshd's: `SSH_ORIGINAL_COMMAND` and `SSH_CONNECTION`.
    public static func run(arguments: [String], environment: [String: String], system: System) -> Int32 {
        guard let config = RelayConfig(arguments: arguments) else {
            return refuse("mc-relay: bad arguments on the authorized_keys line", system)
        }
        switch RelayRequest.classify(originalCommand: environment["SSH_ORIGINAL_COMMAND"]) {
        case .refused:
            return refuse("mc-relay: this key only opens AI Mission Control", system)
        case .attach(let session):
            guard let tmux = tmuxCandidates.first(where: system.isExecutable) else {
                return fail("mc-relay: tmux is not installed on the host", system)
            }
            system.exec(tmux, ["tmux", "-L", RelayRequest.tmuxServer, "attach", "-t", "=" + session])
            return fail("mc-relay: could not start tmux", system)
        case .control:
            return bridge(config, connection: environment["SSH_CONNECTION"], system: system)
        }
    }

    /// The line that tells the host who is connecting, written before any client byte.
    static func hello(config: RelayConfig, connection: String?) -> Data? {
        let message = ClientMessage.relayHello(
            address: ClientDevice.address(fromConnection: connection), keyFingerprint: config.keyFingerprint)
        return try? LineCodec.encode(message)
    }

    private static func bridge(_ config: RelayConfig, connection: String?, system: System) -> Int32 {
        guard let socket = RelayBridge.connect(path: config.socketPath) else {
            return fail("mc-relay: AI Mission Control is not running on the host", system)
        }
        defer { close(socket) }
        guard let hello = hello(config: config, connection: connection), RelayBridge.writeAll(socket, hello),
              RelayBridge.pump(input: system.input, output: system.output, socket: socket)
        else { return failedStatus }
        return 0
    }

    private static func refuse(_ message: String, _ system: System) -> Int32 {
        _ = RelayBridge.writeAll(system.errorOutput, Data((message + "\n").utf8))
        return refusedStatus
    }

    private static func fail(_ message: String, _ system: System) -> Int32 {
        _ = RelayBridge.writeAll(system.errorOutput, Data((message + "\n").utf8))
        return failedStatus
    }
}
