import Darwin
import Foundation
import MCProtocol

/// `mc-relay`: the forced command behind the app's SSH key on the Studio.
///
/// sshd runs it for every connection made with that key, whatever the client asked for.
/// It does one of three things and nothing else: bridge the connection to the host's
/// control socket (telling the host first which device this is), replace itself with
/// `tmux attach` to one named window of the app's own tmux server once the host allowed it
/// for a presence proof (`RelayAttach`), or carry one TCP
/// connection to a Studio loopback port the host names as a live session's dev server
/// (`RelayForward`). It never starts a shell and never runs the client's text.
public enum Relay {
    public static let refusedStatus: Int32 = 77
    public static let failedStatus: Int32 = 1
    /// What an Octopod on the laptop from before SEC1 is told when it tries to attach.
    public static let legacyAttachMessage =
        "mc-relay: this Studio needs Touch ID to show its terminal, which this laptop's Octopod cannot ask for. Update Octopod on this laptop."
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
        public var forwardLimits: RelayForward.Limits

        public init(
            input: Int32,
            output: Int32,
            errorOutput: Int32,
            isExecutable: @escaping (String) -> Bool,
            exec: @escaping (String, [String]) -> Void,
            forwardLimits: RelayForward.Limits = RelayForward.Limits()
        ) {
            self.input = input
            self.output = output
            self.errorOutput = errorOutput
            self.isExecutable = isExecutable
            self.exec = exec
            self.forwardLimits = forwardLimits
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
            return refuse("mc-relay: this key only opens Octopod", system)
        case .legacyAttach:
            return refuse(Self.legacyAttachMessage, system)
        case .attach(let session, let proof):
            guard let tmux = tmuxCandidates.first(where: system.isExecutable) else {
                return fail("mc-relay: tmux is not installed on the host", system)
            }
            if let refusal = RelayAttach.authorize(
                window: session, proof: proof, config: config, connection: environment["SSH_CONNECTION"],
                timeoutMs: system.forwardLimits.authorizationTimeoutMs) {
                return refuse(refusal.message, system)
            }
            system.exec(tmux, ["tmux", "-L", RelayRequest.tmuxServer, "attach", "-t", "=" + session])
            return fail("mc-relay: could not start tmux", system)
        case .control:
            return bridge(config, connection: environment["SSH_CONNECTION"], system: system)
        case .forward(let port):
            return forward(port, config: config, connection: environment["SSH_CONNECTION"], system: system)
        }
    }

    /// The line that tells the host who is connecting, written before any client byte.
    static func hello(config: RelayConfig, connection: String?) -> Data? {
        let message = ClientMessage.relayHello(
            address: ClientDevice.address(fromConnection: connection), keyFingerprint: config.keyFingerprint,
            presenceKey: config.presenceKey)
        return try? LineCodec.encode(message)
    }

    private static func bridge(_ config: RelayConfig, connection: String?, system: System) -> Int32 {
        guard let socket = RelayBridge.connect(path: config.socketPath) else {
            return fail("mc-relay: Octopod is not running on the host", system)
        }
        defer { close(socket) }
        guard let hello = hello(config: config, connection: connection), RelayBridge.writeAll(socket, hello),
              RelayBridge.pump(input: system.input, output: system.output, socket: socket)
        else { return failedStatus }
        return 0
    }

    /// Forward mode: the host must name `port` as a live session's dev server first; the
    /// control connection is held open (the host's lease) until the forward ends.
    private static func forward(_ port: Int, config: RelayConfig, connection: String?, system: System) -> Int32 {
        guard let control = RelayBridge.connect(path: config.socketPath) else {
            return fail("mc-relay: Octopod is not running on the host", system)
        }
        defer { close(control) }
        guard let hello = hello(config: config, connection: connection),
              let address = RelayForward.authorize(
                port: port, control: control, hello: hello, timeoutMs: system.forwardLimits.authorizationTimeoutMs)
        else {
            return refuse("mc-relay: port \(port) is not a dev server of a live session", system)
        }
        guard let socket = RelayForward.connect(port: port, address: address) else {
            return fail("mc-relay: nothing accepts connections on port \(port)", system)
        }
        defer { close(socket) }
        let ending = RelayForward.pump(
            input: system.input, output: system.output, socket: socket, control: control,
            idleTimeoutMs: system.forwardLimits.idleTimeoutMs)
        switch ending {
        case .closed, .idle: return 0
        case .hostGone: return fail("mc-relay: Octopod stopped", system)
        case .failed: return failedStatus
        }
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
