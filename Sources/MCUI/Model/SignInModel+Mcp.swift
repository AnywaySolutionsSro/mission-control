import Foundation
import MCClient
import MCProtocol

/// Opening an MCP server's sign-in page on this Mac. The page's callback is `localhost:<port>`
/// on the Studio, where the session's own agent waits for it, so on a client that port is
/// forwarded first, as one of the session's ports (the relay authorizes the ports a
/// session's processes listen on). On the Studio the page just opens.
extension SignInModel {
    func openMcpPage(_ url: URL, sessionId: String) async -> LoginOpening {
        var forwarded: Int?
        if let forwarder = ports.forwarder, let callback = SignInLinks.callback(of: url.absoluteString) {
            let port = SessionPort(sessionId: sessionId, port: callback.port, processName: "mcp-sign-in", address: .loopbackV4)
            do {
                _ = try await forwarder.open(port, exactLocalPort: true)
            } catch {
                return .failed("Couldn’t forward port \(callback.port) to the Studio. " + Self.describe(error, port: callback.port))
            }
            ports.syncForwards()
            forwarded = callback.port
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
