import Foundation
import MCProtocol
import SwiftUI

/// Something about the open session the user should know before typing, shown above its
/// conversation (spec §8). Banners take no keyboard focus and never move the conversation's
/// scroll position: each action has its own key or menu row too.
enum SessionBanner: Equatable, Identifiable {
    /// Codex doesn't trust the folder: it reads only and asks before every change (spec §7.3).
    case untrustedFolder
    /// MCP servers that need a sign-in, by name (sanitized, at most `maxServers`).
    case mcpNeedsAuth([String])
    /// The agent's sign-in ended.
    case loginRequired(AgentKind)
    /// The agent stopped when the Studio or the host restarted; the next message resumes it.
    case interrupted
    /// The installed agent reports a version Octopod can't drive (sanitized).
    case unsupportedVersion(String)
    /// The subscription's limit stopped the turn; when it resets, if known.
    case usageLimit(resetsAt: Date?)
    /// The Studio paused the session: it cannot keep the session's record (a full disk).
    case paused(SessionPause)
    /// The session's agent crashed; Resume continues its conversation.
    case crashed

    static let maxServers = 8

    /// Which banner this is, whatever it carries: a banner that only updates (another
    /// server, a later reset) stays in place; one that replaces another arrives with its
    /// motion. `banners(for:)` lists each kind at most once.
    var id: String {
        switch self {
        case .untrustedFolder: "untrusted-folder"
        case .mcpNeedsAuth: "mcp-needs-auth"
        case .loginRequired: "login-required"
        case .interrupted: "interrupted"
        case .unsupportedVersion: "unsupported-version"
        case .usageLimit: "usage-limit"
        case .paused: "paused"
        case .crashed: "crashed"
        }
    }

    /// The banners for `session`, in the order they show. `agent` is the host's inventory
    /// row for the session's agent (an installed agent it cannot use has an unsupported
    /// version); `now` dates the subscription's windows. A pause comes first: nothing else
    /// moves until it ends. The usage limit shows for a Claude session that no turn runs
    /// in (a turn the limit stopped leaves it idle). The crash shows only for a session the
    /// host says crashed (`SessionLifecycleState.crashed`) and that is still errored, and
    /// never beside a sign-in banner, which says what to do first. A server turned off in
    /// Octopod (`mcpOff`) never counts toward the MCP sign-in banner.
    @MainActor static func banners(
        for session: SessionInfo, lifecycle: SessionLifecycleState?, catalog: SessionCatalog?,
        usage: SubscriptionUsage?, agent: AgentStatus? = nil, now: Date = Date(), mcpOff: Set<String> = []
    ) -> [SessionBanner] {
        var banners: [SessionBanner] = []
        if let paused = lifecycle?.paused {
            banners.append(.paused(paused))
        }
        if lifecycle?.needsLogin == true {
            banners.append(.loginRequired(session.agent))
        }
        if let version = unsupportedVersion(agent, of: session) {
            banners.append(.unsupportedVersion(version))
        }
        if session.status == .interrupted {
            banners.append(.interrupted)
        }
        let atLimit = session.agent == .claude && AppModel.isAtLimit(usage, now: now)
        if atLimit, let usage, session.status == .idle || session.status == .errored {
            banners.append(.usageLimit(resetsAt: resetTime(usage, now: now)))
        } else if session.status == .errored, lifecycle?.crashed == true, lifecycle?.needsLogin != true {
            banners.append(.crashed)
        }
        if session.restriction == .untrustedFolder {
            banners.append(.untrustedFolder)
        }
        let needAuth = (catalog?.mcp ?? []).filter { $0.state == .needsAuth && !mcpOff.contains($0.name) }
        if !needAuth.isEmpty {
            banners.append(.mcpNeedsAuth(PanelServer.rows(needAuth).prefix(maxServers).map(\.name)))
        }
        return banners
    }

    /// The version of an installed agent the host can't use. One that reports no version
    /// is not answering at all, which Settings › Agents says; it gets no banner here.
    private static func unsupportedVersion(_ agent: AgentStatus?, of session: SessionInfo) -> String? {
        guard let agent, agent.agent == session.agent, agent.installed, !agent.usable, let version = agent.version
        else { return nil }
        return CardText.plain(version, maxLength: AgentStore.Limits.version)
    }

    /// The earliest future reset of a window at its limit.
    @MainActor private static func resetTime(_ usage: SubscriptionUsage, now: Date) -> Date? {
        [(usage.fiveHourPercent, usage.fiveHourResetsAt), (usage.sevenDayPercent, usage.sevenDayResetsAt)]
            .filter { ($0.0 ?? 0) >= AppModel.limitPercent }
            .compactMap(\.1)
            .filter { $0 > now }
            .min()
    }

    // MARK: Text

    func title(agentName: String) -> String {
        switch self {
        case .untrustedFolder: "Codex doesn't trust this folder yet"
        case .mcpNeedsAuth(let names): names.count == 1 ? "MCP server \(names[0]) needs you to sign in" : "MCP servers need you to sign in"
        case .loginRequired: agentName + " needs you to sign in"
        case .interrupted: "This session was interrupted"
        case .unsupportedVersion(let version):
            version.isEmpty ? "This \(agentName) version isn't supported" : "\(agentName) \(version) isn't supported"
        case .usageLimit: "Usage limit reached"
        case .paused(.diskFull): "The Studio's disk is full"
        case .paused: "The Studio paused this session"
        case .crashed: agentName + " stopped unexpectedly"
        }
    }

    func message(now: Date) -> String {
        switch self {
        case .untrustedFolder:
            "It asks before every change. To trust it, open the session in a terminal and answer Codex's own question."
        case .mcpNeedsAuth(let names):
            names.count == 1 ? "Its tools are off until you sign in." : names.joined(separator: ", ") + ": their tools are off until you sign in."
        case .loginRequired: "Its sign-in ended. Sign in again from here; the session picks it up."
        case .interrupted: "Its agent stopped when the Studio restarted. Your next message resumes it."
        case .unsupportedVersion: "Octopod can't drive it. Open the session in a terminal, or update Octopod."
        case .usageLimit(let resetsAt):
            resetsAt.map { "It resets in " + Age.format(from: now, to: $0) + ". Nothing retries by itself." }
                ?? "Nothing retries by itself."
        case .paused(.diskFull): "Nothing is lost. Free some space on the Studio and the session continues by itself."
        case .paused: "It can't save the session's record. Nothing is lost; it continues once it can save again."
        case .crashed: "The conversation is kept. Resume continues it."
        }
    }

    var symbol: String {
        switch self {
        case .untrustedFolder: "lock.shield"
        case .mcpNeedsAuth: "server.rack"
        case .loginRequired: "person.crop.circle.badge.exclamationmark"
        case .interrupted: "pause.circle"
        case .unsupportedVersion: "exclamationmark.triangle"
        case .usageLimit: "hourglass"
        case .paused: "externaldrive.badge.exclamationmark"
        case .crashed: "exclamationmark.octagon"
        }
    }

    var isUrgent: Bool {
        switch self {
        case .loginRequired, .usageLimit, .unsupportedVersion, .paused, .crashed: true
        case .untrustedFolder, .mcpNeedsAuth, .interrupted: false
        }
    }
}

/// What a banner's button does.
struct SessionBannerActions {
    let openInTerminal: () -> Void
    let signIn: () -> Void
    let openMcp: () -> Void
    let resume: () -> Void
    /// The MCP banner's **Don't ask for these**; nil where servers can't be turned off in
    /// Octopod (a Codex session, or a Studio without it).
    var dontAskMcp: (() -> Void)?

    static let dontAskTitle = "Don't ask for these"

    /// The button's title, key hint and action; nil for a banner without one.
    func button(for banner: SessionBanner) -> (title: String, key: String?, perform: () -> Void)? {
        switch banner {
        case .untrustedFolder, .unsupportedVersion: ("Open in terminal", "⌘T", openInTerminal)
        case .loginRequired: ("Sign in", nil, signIn)
        case .mcpNeedsAuth: ("MCP servers", nil, openMcp)
        case .crashed: ("Resume", nil, resume)
        case .interrupted, .usageLimit, .paused: nil
        }
    }

    /// A second, quieter button: only the MCP banner's **Don't ask for these**.
    func secondary(for banner: SessionBanner) -> (title: String, perform: () -> Void)? {
        guard case .mcpNeedsAuth = banner, let dontAskMcp else { return nil }
        return (Self.dontAskTitle, dontAskMcp)
    }
}

/// The open session's notices (SES1), stacked above the conversation, one slim line each.
struct SessionBanners: View {
    let banners: [SessionBanner]
    let agent: AgentKind
    let now: Date
    let actions: SessionBannerActions
    /// Room under the last notice; none while there is no notice.
    let trailingGap: CGFloat
    /// A notice's ×: it goes until it changes.
    let onDismiss: (SessionBanner) -> Void

    var body: some View {
        VStack(spacing: Metrics.xs) {
            ForEach(banners) { banner in
                SessionBannerRow(
                    banner: banner, agentName: AgentBadge.style(for: agent).label, now: now,
                    button: actions.button(for: banner), secondary: actions.secondary(for: banner),
                    onDismiss: onDismiss)
                    .arrives(.banner)
            }
        }
        .padding(.bottom, banners.isEmpty ? 0 : trailingGap)
    }
}

/// One notice on one line: its icon, its title and the start of its message, its button and
/// ×. The whole text is the line's tooltip, and a click on the text shows all of it.
struct SessionBannerRow: View {
    let banner: SessionBanner
    let agentName: String
    let now: Date
    let button: (title: String, key: String?, perform: () -> Void)?
    /// A second, quieter button (the MCP notice's **Don't ask for these**).
    let secondary: (title: String, perform: () -> Void)?
    /// The ×: this notice goes until it changes or clears.
    let onDismiss: (SessionBanner) -> Void
    @State private var isExpanded: Bool

    init(
        banner: SessionBanner, agentName: String, now: Date, button: (title: String, key: String?, perform: () -> Void)?,
        secondary: (title: String, perform: () -> Void)? = nil, onDismiss: @escaping (SessionBanner) -> Void,
        isExpanded: Bool = false
    ) {
        self.banner = banner
        self.agentName = agentName
        self.now = now
        self.button = button
        self.secondary = secondary
        self.onDismiss = onDismiss
        _isExpanded = State(initialValue: isExpanded)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
        let tint = banner.isUrgent ? Palette.danger : Palette.warning
        HStack(spacing: Metrics.sm) {
            Image(systemName: banner.symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Button(action: toggle) { text }
                .buttonStyle(.plain)
                .focusable(false)
                .help(fullText)
                .accessibilityLabel(Text(verbatim: fullText))
                .accessibilityHint(Text(verbatim: isExpanded ? "Shows one line" : "Shows the whole notice"))
            Spacer(minLength: Metrics.sm)
            if let secondary {
                Button(action: secondary.perform) {
                    PillLabel(title: secondary.title, symbol: nil, key: nil)
                }
                .buttonStyle(PillStyle(kind: .quiet))
                .controlSize(.small)
                .focusable(false)
                .fixedSize()
            }
            if let button {
                Button(action: button.perform) {
                    PillLabel(title: button.title, symbol: nil, key: button.key)
                }
                .buttonStyle(PillStyle(kind: .outline))
                .controlSize(.small)
                // A notice never takes the keyboard from the composer.
                .focusable(false)
                .fixedSize()
            }
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(IconButtonStyle(isOn: false))
            .focusable(false)
            .help("Put this notice away until it changes")
            .accessibilityLabel(Text(verbatim: "Dismiss notice"))
        }
        .padding(.leading, Metrics.md)
        .padding(.trailing, Metrics.xs)
        .padding(.vertical, Metrics.xxs)
        .frame(minHeight: Metrics.controlHeight)
        .flatLayer(shape, fill: Layers.rail)
        .overlay(shape.strokeBorder(tint.opacity(0.35), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: banner.title(agentName: agentName)))
    }

    /// The title in bold, then the message: on one line, or all of it once expanded.
    private var text: some View {
        Text(Self.styled(title: banner.title(agentName: agentName), message: banner.message(now: now)))
            .font(Typography.secondary)
            .lineLimit(isExpanded ? nil : 1)
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: isExpanded)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
    }

    /// The title in the primary ink and semibold, then the message in the secondary ink.
    static func styled(title: String, message: String) -> AttributedString {
        var head = AttributedString(title)
        head.foregroundColor = Palette.textPrimary
        head.inlinePresentationIntent = .stronglyEmphasized
        var tail = AttributedString("  " + message)
        tail.foregroundColor = Palette.textSecondary
        return head + tail
    }

    /// "Title. Message", for the tooltip and VoiceOver.
    var fullText: String {
        banner.title(agentName: agentName) + ". " + banner.message(now: now)
    }

    func toggle() {
        isExpanded.toggle()
    }

    func dismiss() {
        onDismiss(banner)
    }
}
