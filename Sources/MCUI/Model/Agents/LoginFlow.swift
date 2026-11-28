import Foundation
import MCProtocol

/// Which window asked for the sign-in: the sheet opens there.
public enum LoginOrigin: Equatable, Sendable {
    case session, settings
}

/// A sign-in of the host's agent, driven from this Mac. Holds no token: only the link the
/// host's sign-in window showed, Codex's device code and the outcome.
public struct LoginFlow: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// `beginLogin` sent; the host is opening its sign-in window.
        case starting
        case prompt(LoginPrompt)
        /// The pasted code is on its way to the host.
        case submitting
        case succeeded
        case failed(String)
    }

    public let agent: AgentKind
    public let origin: LoginOrigin
    public let phase: Phase

    func with(phase: Phase) -> LoginFlow {
        LoginFlow(agent: agent, origin: origin, phase: phase)
    }

    /// The prompt shown before the code was submitted, if there was one.
    public var prompt: LoginPrompt? {
        if case .prompt(let prompt) = phase { return prompt }
        return nil
    }

    public var isFinished: Bool {
        switch phase {
        case .succeeded, .failed: true
        case .starting, .prompt, .submitting: false
        }
    }
}

/// What the host's sign-in asks: open `link`, then enter `userCode` there (Codex) or paste
/// the page's code back (Claude).
public struct LoginPrompt: Equatable, Sendable {
    public let link: LoginLink
    public let userCode: String?
    public let expiresAt: Date?

    /// Codex's device code (`ABCD-12345`): letters, digits and dashes, at most 16; anything
    /// else is dropped rather than shown.
    static func cleanCode(_ code: String?) -> String? {
        guard let code, (1...16).contains(code.count),
              code.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
        else { return nil }
        return code
    }

    /// "Expires in 14:05", "Expired", or nil without an expiry.
    public func countdown(now: Date) -> String? {
        guard let expiresAt else { return nil }
        let seconds = Int(expiresAt.timeIntervalSince(now).rounded(.down))
        guard seconds > 0 else { return "Code expired — start again" }
        return String(format: "Expires in %d:%02d", seconds / 60, seconds % 60)
    }
}

/// The sign-in link, checked before it is shown or opened: only an `https` address with a
/// host and no user, password or port. Anything else is never opened.
public enum LoginLink: Equatable, Sendable {
    case valid(URL)
    case invalid

    static let maxBytes = 4_096
    static let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)

    public init(_ raw: String) {
        guard raw.utf8.count <= Self.maxBytes,
              !raw.unicodeScalars.contains(where: Self.forbidden.contains),
              let parts = URLComponents(string: raw), parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil, parts.port == nil,
              let host = parts.host, !host.isEmpty, let url = parts.url
        else {
            self = .invalid
            return
        }
        self = .valid(url)
    }

    public var url: URL? {
        if case .valid(let url) = self { return url }
        return nil
    }

    /// The address as shown: the link itself, or why there is none.
    public var display: String {
        url?.absoluteString ?? "The host sent a link that isn’t a secure https address, so it isn’t shown."
    }
}

/// The code Claude's sign-in page shows, pasted back here: the same rule the host applies
/// (8 to 512 of `A–Z a–z 0–9 _ . ~ # -`), so a mistyped code is explained before sending.
public enum LoginCode {
    public static func clean(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func problem(_ raw: String) -> String? {
        let code = clean(raw)
        if code.isEmpty {
            return "Paste the code the sign-in page shows."
        }
        guard (8...512).contains(code.utf8.count),
              code.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "_.~#-".contains($0)) })
        else {
            return "That doesn’t look like a sign-in code. Copy it again from the page."
        }
        return nil
    }
}
