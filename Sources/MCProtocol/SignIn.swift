import Foundation

/// R1-auth: a sign-in page a session shows (MCP OAuth, `/login`, Codex) whose `redirect_uri`
/// is `http://localhost:<port>/…` on the Studio. From another Mac the browser must open on
/// that Mac with `localhost:<port>` forwarded to the Studio; on the Studio it just opens.
///
/// Only an `https` page with no user or password, whose `redirect_uri` is plain `http` on a
/// loopback host with an unprivileged port, is ever a sign-in link: a callback to any other
/// host is refused, so nothing is forwarded for it.
public struct SignInLink: Codable, Sendable, Hashable, Identifiable {
    public let sessionId: String
    public let url: String
    /// The callback's port, the same on the Studio and on the Mac that signs in.
    public let port: Int
    /// The sign-in page's host, for the card.
    public let site: String

    public var id: String { sessionId + " " + url }

    /// Nil unless `url` is a sign-in link (`SignInLinks.callback(of:)`).
    public init?(sessionId: String, url: String) {
        guard let callback = SignInLinks.callback(of: url) else { return nil }
        self.sessionId = sessionId
        self.url = url
        port = callback.port
        site = callback.site
    }

    /// What a client checks again before acting on a link it was sent: the URL is a sign-in
    /// link, and its port and site are what the link says.
    public var isValid: Bool {
        SignInLink(sessionId: sessionId, url: url) == self
    }
}

public enum SignInLinks {
    public static let maxURLBytes = 4_096
    /// Links taken from one screen.
    public static let maxPerText = 4
    /// What `URLComponents` may call a loopback host.
    static let loopbackHosts: Set<String> = ["localhost", "127.0.0.1", "::1", "[::1]"]

    /// The distinct sign-in links in `text`, in order of appearance. `width` is the columns
    /// of the pane `text` was read from (nil for text that is not a screen).
    public static func find(in text: String, sessionId: String, width: Int? = nil) -> [SignInLink] {
        var found: [SignInLink] = []
        for candidate in candidates(in: text, width: width) {
            guard found.count < maxPerText else { break }
            if let link = SignInLink(sessionId: sessionId, url: candidate), !found.contains(link) {
                found.append(link)
            }
        }
        return found
    }

    /// Every `https` URL in `text`. Claude Code breaks a long URL into lines itself (2.1.332's
    /// MCP sign-in), which a joined tmux capture keeps apart: a URL that runs to the end of a
    /// line `width` columns long goes on at the start of the next. The whole URL comes
    /// first; the first piece alone only when it names another callback port (a cut inside
    /// the port), which the host's check of the session's listening ports settles.
    static func candidates(in text: String, width: Int?) -> [String] {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var found: [String] = []
        for (index, line) in lines.enumerated() {
            for match in line.matches(of: /https:\/\/[^\s"'<>`]+/) {
                let piece = String(match.output)
                guard let width, match.range.upperBound == line.endIndex, line.count == width,
                      let whole = joined(piece, with: lines[(index + 1)...], width: width)
                else {
                    found.append(piece)
                    continue
                }
                found.append(whole)
                if callback(of: piece)?.port != callback(of: whole)?.port { found.append(piece) }
            }
        }
        return found
    }

    /// `piece` with the lines that continue it, or nil when none does. A continuation starts
    /// the line with URL characters and is not a URL of its own; only a full line wraps on.
    private static func joined(_ piece: String, with rest: ArraySlice<Substring>, width: Int) -> String? {
        var whole = piece
        for line in rest {
            let next = line.prefix { !$0.isWhitespace && !"\"'<>`".contains($0) }
            guard !next.isEmpty, !next.contains("://") else { break }
            whole += next
            guard next.count == line.count, line.count == width else { break }
        }
        return whole == piece ? nil : whole
    }

    /// The callback port and the page's host of a sign-in URL, or nil when it is not one.
    public static func callback(of link: String) -> (port: Int, site: String)? {
        guard link.utf8.count <= maxURLBytes, let page = URLComponents(string: link), page.scheme == "https",
              page.user == nil, page.password == nil, let site = page.host, !site.isEmpty,
              let redirect = page.queryItems?.first(where: { $0.name == "redirect_uri" })?.value,
              let port = loopbackPort(redirect)
        else { return nil }
        return (port, site)
    }

    /// The port of `http://<loopback>:<port>/…`, or nil for any other callback.
    static func loopbackPort(_ redirect: String) -> Int? {
        guard let callback = URLComponents(string: redirect), callback.scheme == "http",
              callback.user == nil, callback.password == nil,
              let host = callback.host, loopbackHosts.contains(host.lowercased()),
              let port = callback.port, SessionPort.isValid(port: port)
        else { return nil }
        return port
    }
}
