import AppKit
import Foundation
import MCClient
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// MCP1: an MCP server's sign-in page opens in this Mac's browser; on a laptop its return
/// port is forwarded first, as one of the session's ports. No browser opens and no ssh runs:
/// the opener records and the forward's launcher launches nothing.
@MainActor
struct McpPageOpeningTests {
    static let session = "s-e5d2"
    static let page = URL(string: "https://auth.example.com/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A43117%2Fcallback")!

    func makeModel(client: Bool = true, taken: Set<Int> = [], opener: any URLOpening) -> (SignInModel, PortsModel) {
        let ports = PortsModel(opener: RecordingOpener())
        ports.use(client ? PortForwarder(host: PortFixtures.studio, launcher: InertForwardLauncher(), probe: OpenLoopback(taken: taken)) : nil)
        return (SignInModel(ports: ports, opener: opener, thisMac: "MacBook Air"), ports)
    }

    @Test func onALaptopTheReturnPortIsForwardedAsTheSessions() async {
        let opener = RecordingOpener()
        let (model, ports) = makeModel(opener: opener)
        #expect(await model.openMcpPage(Self.page, sessionId: Self.session, port: 43117) == .opened(forwardedPort: 43117))
        #expect(ports.forwards == [ForwardKey(sessionId: Self.session, remotePort: 43117): 43117])
        #expect(opener.opened == [Self.page])
        // A page whose return is not this Mac's loopback needs no forward.
        let plain = URL(string: "https://claude.ai/connect/x")!
        #expect(await model.openMcpPage(plain, sessionId: Self.session, port: nil) == .opened(forwardedPort: nil))
    }

    @Test func aForwardOrABrowserThatFailsSaysSoAndLeavesNothingOpen() async {
        let (taken, _) = makeModel(taken: [43117], opener: RecordingOpener())
        guard case .failed(let reason) = await taken.openMcpPage(Self.page, sessionId: Self.session, port: 43117) else { Issue.record("opened"); return }
        #expect(reason.hasPrefix("Couldn’t forward port 43117 to the Studio."))
        let (refused, ports) = makeModel(opener: FailingOpener())
        #expect(await refused.openMcpPage(Self.page, sessionId: Self.session, port: 43117) == .failed(SignInModel.noBrowser))
        #expect(ports.forwards.isEmpty)
        let (studio, _) = makeModel(client: false, opener: FailingOpener())
        #expect(await studio.openMcpPage(Self.page, sessionId: Self.session, port: 43117) == .failed(SignInModel.noBrowser))
    }

    @Test func thePanelSaysHowOpeningWentAndOffersTheSheet() {
        #expect(McpPanel.openingText(nil) == McpPanel.openingText(.idle) && McpPanel.openingText(nil)?.contains("when you click") == true)
        #expect(McpPanel.openTitle(nil) == "Open in browser" && McpPanel.openTitle(.opened(forwardedPort: nil)) == "Open again")
        #expect(McpPanel.openingText(.opening) == "Opening it in your browser…")
        #expect(McpPanel.openingText(.opened(forwardedPort: 1))?.hasPrefix("Opened in your browser") == true)
        #expect(McpPanel.openingText(.failed("No browser")) == "No browser")
        #expect(McpSignInView.openingColor(.failed("x")) == Palette.warning && McpSignInView.openingColor(nil) == Palette.textSecondary)
        let servers = PanelServer.rows([McpServerInfo(name: "cf", state: .needsAuth, toolCount: nil)])
        for opening in [nil, .opening, .opened(forwardedPort: 43117), .failed("Couldn’t forward port 43117 to the Studio.")] as [LoginOpening?] {
            var signIn = McpSignIn(server: "cf", page: .page(host: "auth.example.com", url: Self.page.absoluteString), sentAt: Fixtures.now)
            signIn.opening = opening
            let panel = McpPanel(servers: servers, signIn: signIn, onSignIn: { _ in }, onManage: {}, onOpen: {})
            #expect(renderPNG(NSHostingController(rootView: panel.frame(width: 520, height: 400)), size: CGSize(width: 520, height: 400)) != nil)
        }
    }

    @Test func theModelTakesTheHostsMcpReplies() {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now }, ports: PortsModel(opener: RecordingOpener()))
        model.onSend = { _ in }
        model.apply(.mcpServers(McpServerList(agent: .codex, projectPath: nil, servers: [])))
        model.mcp.open(McpSheet(agent: .codex, projectPath: nil))
        #expect(model.mcp.list == McpServerList(agent: .codex, projectPath: nil, servers: []))
    }
}
