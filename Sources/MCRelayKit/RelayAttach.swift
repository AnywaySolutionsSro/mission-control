import Darwin
import Foundation
import MCProtocol

/// `mc-relay`'s attach check (SEC1 I1): before it runs `tmux attach`, the relay asks the host
/// over the control socket (`authorizeAttach`) with the laptop's presence proof. The host
/// checks the proof for exactly this window, spends it, and allows only a window it opened.
/// No socket, no answer, or any answer but "allowed" for this window refuses.
enum RelayAttach {
    /// Why an attach was refused, as the relay prints it.
    enum Refusal: Equatable {
        /// No host, no answer, or an answer that is not about this window.
        case noAnswer
        /// The host said no: its reason, made safe to print, or nil when it gave none.
        case refused(String?)

        var message: String {
            switch self {
            case .noAnswer: "mc-relay: the Studio did not answer; is Octopod running there?"
            case .refused(let reason?): "mc-relay: the Studio refused this terminal: " + reason
            case .refused(nil): "mc-relay: the Studio refused this terminal: it is not a window Octopod opened"
            }
        }
    }

    /// The longest host reason the relay prints.
    static let maxReasonCharacters = 300

    static func authorize(
        window: String, proof: PresenceProof, config: RelayConfig, connection: String?, timeoutMs: Int32
    ) -> Refusal? {
        guard let hello = Relay.hello(config: config, connection: connection),
              let control = RelayBridge.connect(path: config.socketPath)
        else { return .noAnswer }
        defer { close(control) }
        return ask(window: window, proof: proof, control: control, hello: hello, timeoutMs: timeoutMs)
    }

    /// Sends `hello` and `authorizeAttach` on `control`, then reads one line: nil when the
    /// host allowed this window, else why not.
    static func ask(window: String, proof: PresenceProof, control: Int32, hello: Data, timeoutMs: Int32) -> Refusal? {
        guard let request = try? LineCodec.encode(ClientMessage.authorizeAttach(window: window, proof: proof)),
              RelayBridge.writeAll(control, hello + request),
              let line = RelayForward.readLine(control, timeoutMs: timeoutMs),
              let answer = try? LineCodec.decode(ServerMessage.self, from: line)
        else { return .noAnswer }
        switch answer {
        case .attachAuthorized(window, true): return nil
        case .attachAuthorized(window, false): return .refused(nil)
        case .error(let reason): return .refused(printable(reason))
        case .failure(let error): return .refused(printable(error.message))
        default: return .noAnswer
        }
    }

    /// `reason` with anything a terminal could act on (control characters, escapes) replaced,
    /// and cut to `maxReasonCharacters`.
    static func printable(_ reason: String) -> String {
        String(String.UnicodeScalarView(reason.unicodeScalars.prefix(maxReasonCharacters).map {
            $0.properties.generalCategory == .control || $0.properties.generalCategory == .format ? " " : $0
        }))
    }
}
