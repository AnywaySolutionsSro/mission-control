import Foundation
import MCClient
import MCProtocol

/// Opening an MCP server's sign-in page on this Mac. The page's callback is `localhost:<port>`
/// on the Studio, where the session's own agent waits for it, so on a client exactly that
/// port (`McpSignIn.forwardPort`, checked against the page when it came) is forwarded
/// first, as one of the session's ports (the relay authorizes only the ports a session's
/// processes listen on). On the Studio the page just opens.
extension SignInModel {
    func openMcpPage(_ url: URL, sessionId: String, port callback: Int?) async -> LoginOpening {
        var forwarded: Int?
        if let forwarder = ports.forwarder, let callback {
            let port = SessionPort(sessionId: sessionId, port: callback, processName: "mcp-sign-in", address: .loopbackV4)
            do {
                _ = try await forwarder.open(port, exactLocalPort: true)
            } catch {
                return .failed("Couldn’t forward port \(callback) to the Studio. " + Self.describe(error, port: callback))
            }
            ports.syncForwards()
            forwarded = callback
        }
        guard opener.open(url) else {
            if let forwarded {
                ports.forwarder?.stop(ForwardKey(sessionId: sessionId, remotePort: forwarded))
                ports.syncForwards()
            }
            return .failed(Self.noBrowser)
        }
        return .opened(forwardedPort: forwarded)
    }
}
