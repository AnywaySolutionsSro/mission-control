import Foundation
import MCHost
import MCProtocol

/// Where a logo pick comes from: the project page's "Find a logo" grid, or the grid of a
/// supervisor message that proposed some.
public enum LogoPickSource: Hashable, Sendable {
    case search
    case message(UUID)
}

/// Project logos: showing them everywhere, and setting one from the project page. Nothing
/// here sets a logo by itself: every `setProjectLogo` is the user's click (a grid tile, a
/// picked file, Remove).
extension AppModel {
    /// The project a session runs in; empty for a session that is not known.
    public func projectPath(ofSession id: String) -> String {
        sessions.first { $0.id == id }?.projectPath ?? ""
    }

    /// The agent a session runs; `.unknown` for a session that is not known.
    public func agent(ofSession id: String) -> AgentKind {
        sessions.first { $0.id == id }?.agent ?? .unknown
    }

    /// The open project page can change its logo: there is a page and the host is reachable.
    public var canChangeLogo: Bool {
        connection == .connected && projectPage != nil
    }

    // MARK: Find a logo

    /// "Find a logo": the host searches the project's repository. No model is involved.
    public func findProjectLogos() {
        guard canChangeLogo, let page = projectPage else { return }
        logos.beginSearch(page.projectPath)
        onSend(.findProjectLogos(projectPath: page.projectPath))
    }

    public func closeLogoSearch() {
        logos.endSearch()
    }

    /// The user's click on a tile: the host sets that image as the logo (after checking it again).
    public func pickLogo(_ choice: LogoChoiceModel, from source: LogoPickSource) {
        guard canChangeLogo, let page = projectPage else { return }
        switch source {
        case .search:
            guard logos.search?.projectPath == page.projectPath, logos.search?.choices?.contains(choice) == true else { return }
            logos.endSearch()
        case .message(let id):
            let target = StartTarget.message(id)
            guard !page.started.contains(target), page.logoProposal(id)?.choices.contains(choice) == true else { return }
            page.markStarted(target)
        }
        onSend(.setProjectLogo(projectPath: page.projectPath, candidatePath: choice.id))
    }

    // MARK: A file, or none

    /// "Choose file…": opens the file importer.
    public func beginLogoFilePick() {
        guard canChangeLogo else { return }
        logos.isPickingFile = true
    }

    /// The importer's answer. The file is checked and rasterized here (at most 1 MiB is ever
    /// read), then sent as a small PNG the host checks again.
    public func logoFilePicked(_ result: Result<URL, any Error>) {
        guard canChangeLogo, let page = projectPage, case .success(let url) = result else { return }
        switch Self.readLogo(at: url) {
        case .success(let logo):
            onSend(.setProjectLogo(projectPath: page.projectPath, image: logo.png))
        case .failure(let error):
            showToast(.error, "That file can’t be the logo: " + error.message + ".")
        }
    }

    static func readLogo(at url: URL) -> Result<RasterizedLogo, LogoError> {
        guard let handle = try? FileHandle(forReadingFrom: url),
              let data = try? handle.read(upToCount: ProjectLogoLimits.maxSourceBytes + 1)
        else { return .failure(.undecodable) }
        return LogoRasterizer.rasterize(data)
    }

    /// "Remove": back to the generated monogram.
    public func clearProjectLogo() {
        guard canChangeLogo, let page = projectPage, logos.hasLogo(page.projectPath) else { return }
        onSend(.setProjectLogo(projectPath: page.projectPath))
    }

    // MARK: A proposed message to a session

    /// Whether the proposed message was sent: from this page, or as the host recorded it (a
    /// standing grant sent it, on any client).
    func isReplySent(_ messageId: UUID) -> Bool {
        guard let page = projectPage else { return false }
        return page.started.contains(.message(messageId)) || page.thread.first { $0.id == messageId }?.replySent == true
    }

    /// "Send" on a message the supervisor proposed for a session: sent as if typed there.
    public func sendProposedReply(messageId: UUID) {
        let target = StartTarget.message(messageId)
        guard connection == .connected, let page = projectPage, !isReplySent(messageId),
              let reply = page.replyProposal(messageId), projectPath(ofSession: reply.sessionId) == page.projectPath
        else { return }
        page.markStarted(target)
        // A host that serves grants claims the message once, against a grant and other clients.
        guard hostFeatures.contains(.grants) else { return onSend(.sendText(sessionId: reply.sessionId, text: reply.text)) }
        sendReply(messageId, projectPath: page.projectPath, reply: (reply.sessionId, reply.text), signing: false)
    }

    /// Sends a proposed message's claim: signed with Touch ID, the exact text shown, when the
    /// text needs a proof (`TextPresence`) or `signing` (the host asked for one); a declined
    /// prompt frees the card.
    func sendReply(_ messageId: UUID, projectPath: String, reply: (sessionId: String, text: String), signing: Bool) {
        let make: @MainActor @Sendable (PresenceProof?) -> ClientMessage = { proof in
            .sendProposedReply(messageId: messageId, projectPath: projectPath, text: reply.text, proof: proof)
        }
        guard signing || textNeedsPresence(reply.text, sessionId: reply.sessionId) else { return onSend(make(nil)) }
        sendProven(.message(sessionId: reply.sessionId, text: reply.text), reason: Self.textReason(reply.text), declined: { [weak self] in
            self?.projectPage?.unmarkStarted(.message(messageId))
        }, make)
    }

    /// The host refused a proposed message's send: its card can be used again, unless the host
    /// marked it sent (a grant or another client sent it).
    func proposedReplyRefused(_ subject: HostErrorSubject) {
        guard subject.answers(RequestName.sendProposedReply), let id = subject.itemId.flatMap(UUID.init(uuidString:)) else { return }
        projectPage?.unmarkStarted(.message(id))
    }
}
