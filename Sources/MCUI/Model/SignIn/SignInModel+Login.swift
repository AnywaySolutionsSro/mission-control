import Foundation
import MCClient
import MCProtocol

/// Opening an agent's own sign-in page (Codex's ChatGPT sign-in) on this Mac. Its callback is
/// `localhost:<port>` on the Studio, where Codex waits for it, so on a client the port is
/// forwarded first, exactly as for a session's sign-in links. On the Studio the page just opens.
extension SignInModel {
    /// The forward's owner: no session's, the agent's sign-in.
    static func loginForwardOwner(_ agent: AgentKind) -> String { "login-" + agent.rawValue }

    static let noBrowser = "Couldn’t open the browser on this Mac."

    /// Forwards the page's callback port (on a client), then opens the page. A page without a
    /// loopback callback needs no forward.
    func openLogin(_ url: URL, agent: AgentKind) async -> LoginOpening {
        var forwarded: Int?
        if let forwarder = ports.forwarder, let callback = SignInLinks.callback(of: url.absoluteString) {
            let port = SessionPort(
                sessionId: Self.loginForwardOwner(agent), port: callback.port, processName: "sign-in", address: .loopbackV4)
            do {
                _ = try await forwarder.open(port, exactLocalPort: true)
            } catch {
                return .failed(Self.describeLogin(error, port: callback.port))
            }
            ports.syncForwards()
            forwarded = callback.port
        }
        guard opener.open(url) else {
            if let forwarded { stopLoginForward(agent, port: forwarded) }
            return .failed(Self.noBrowser)
        }
        return .opened(forwardedPort: forwarded)
    }

    /// Ends the forward of the agent's sign-in, if this Mac made one.
    func stopLoginForward(_ agent: AgentKind, port: Int) {
        ports.forwarder?.stop(ForwardKey(sessionId: Self.loginForwardOwner(agent), remotePort: port))
        ports.syncForwards()
    }

    /// Why the page could not be opened here, and what to do instead.
    static func describeLogin(_ error: PortForwardError, port: Int) -> String {
        "Couldn’t forward port \(port) to the Studio. " + describe(error, port: port)
            + " You can sign in on the Studio instead, in Settings › Agents."
    }
}
