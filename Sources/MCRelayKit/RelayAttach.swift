import Darwin
import Foundation
import MCProtocol

/// `mc-relay`'s attach check (SEC1 I1): before it runs `tmux attach`, the relay asks the host
/// over the control socket (`authorizeAttach`) with the laptop's presence proof. The host
/// checks the proof for exactly this window, spends it, and allows only a window it opened.
/// No socket, no answer, or any answer but "allowed" for this window refuses.
enum RelayAttach {
    static func authorize(window: String, proof: PresenceProof, config: RelayConfig, connection: String?, timeoutMs: Int32) -> Bool {
        guard let hello = Relay.hello(config: config, connection: connection),
              let control = RelayBridge.connect(path: config.socketPath)
        else { return false }
        defer { close(control) }
        return ask(window: window, proof: proof, control: control, hello: hello, timeoutMs: timeoutMs)
    }

    /// Sends `hello` and `authorizeAttach` on `control`, then reads one line.
    static func ask(window: String, proof: PresenceProof, control: Int32, hello: Data, timeoutMs: Int32) -> Bool {
        guard let request = try? LineCodec.encode(ClientMessage.authorizeAttach(window: window, proof: proof)),
              RelayBridge.writeAll(control, hello + request),
              let line = RelayForward.readLine(control, timeoutMs: timeoutMs),
              case .attachAuthorized(window, true)? = try? LineCodec.decode(ServerMessage.self, from: line)
        else { return false }
        return true
    }
}
